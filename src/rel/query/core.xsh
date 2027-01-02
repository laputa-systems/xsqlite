##! SELECT execution over tables, views, sqlite_schema, table-valued json_each, VALUES, no table, nested joins, scalar, EXISTS, IN, row-value and FROM subqueries, window functions, and UNION, UNION ALL, INTERSECT and EXCEPT compounds as a pulled connection.Cursor. Compilation rewrites subqueries into plan entries, precomputes uncorrelated subqueries once per statement, resolves named windows and replaces output and ORDER BY window calls with hidden parameters, and enforces limits.expression_depth, limits.compound_terms and limits.sort_rows. Runtime covers lazy source scans, an equality rowid seek, output naming, GROUP BY, HAVING, aggregates with FILTER, DISTINCT arguments, ORDER BY inside aggregates and min/max bare-column selection, window passes through op-window including frames and windows over grouped queries, DISTINCT, ORDER BY, LIMIT, OFFSET, inner, cross, left, right, full, NATURAL, USING and comma joins with SQLite column merging, compounds through compound operators, and executes nested plans through relation.QueryRunner. Window functions run through op-window with named windows, frames and windows over grouped queries, WITH and JSON scalar functions fail Unsupported by name, and misplaced aggregates, window functions and compound shape errors fail with SQLite's messages.

use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.relation
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.fts.read as fts_read
use src.fts.write as fts_write
use src.api.pragma as pragma
use src.catalog.catalog
use src.rel.expr as rel_expr
use src.rel.functions.aggregate
use src.rel.functions.json as fn_json
use src.rel.operators.compound as compound_ops
use src.rel.operators.sort
use src.rel.operators.window as window_ops
use src.rel.query.cte as cte
use src.rel.query.fast_expr
use src.rel.query.functions as function_dispatch
use src.rel.query.group as grouping
use src.rel.query.join as join_layout
use src.rel.query.subquery as subquery
use src.rel.query.window as window_support
use src.rel.value.affinity
use src.rel.value.arithmetic
use src.rel.value.compare as value_compare
use src.rel.value.number
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.tree.index as index_tree
use src.storage.tree.table as table_tree
use src.storage.tree.record_fast
use src.storage.tree.types as tree

type ColumnMeta = {name: Str, affinity: value.Affinity, collation: value.Collation}
type WindowResult = {order: List[Int], values: List[List[value.Value]]}
type TempScope = {views: Map[schema.View], snapshot: cpage.Snapshot?}

pure empty_temp_scope() -> TempScope {
  var views: Map[schema.View] = {}
  TempScope(views: views, snapshot: null)
}

pure temp_scope_of(connection: conn.Connection) -> TempScope {
  for item in connection.attached {
    if ascii_fold(item.name) == "temp" {
      let snapshot: cpage.Snapshot? = item.snapshot
      return TempScope(views: item.schema.views, snapshot: snapshot)
    }
  }
  empty_temp_scope()
}
enum OutputSource { OutputColumn(Int), OutputCompute(ast.Expr), OutputGroupKey(Int) }
type OutputItem = {source: OutputSource}
type AliasBinding = {name: Str, output_index: Int, affinity: value.Affinity, collation: value.Collation, raw: ast.Expr?}
type AliasValue = {name: Str, expr: ast.Expr}
enum OrderSource { OrderOutput(Int), OrderExpression(ast.Expr) }
type OrderKeyPlan = {source: OrderSource, collation: value.Collation, direction: sort.Direction, nulls: sort.NullsOrder}
type EnvSplit = {scopes: List[relation.Scope], groups: List[List[Int]], identity: Bool}
type FunctionPlan = {name: Str, args: List[ast.Expr], source_name: Str, correlated: Bool}
type JoinKeyPlan = {left: fast_expr.FExpr, right: fast_expr.FExpr, affinity: value.Affinity, collation: value.Collation}
type JoinPlan = {
  kind: ast.JoinKind,
  layout: join_layout.JoinLayout,
  left: SourcePlan,
  right: SourcePlan,
  left_scope: relation.Scope,
  right_scope: relation.Scope,
  left_env: EnvSplit,
  on_env: EnvSplit,
  on: ast.Expr?,
  using_scope: relation.Scope,
  using_expr: ast.Expr?,
  right_correlated: Bool,
  keys: List[JoinKeyPlan],
}
type IndexBucket = List[Int]
type JoinChain = {base: SourcePlan, steps: List[JoinPlan]}
type ChainCandidates = {pos: Int, chain: List[Int]}
type ReorderOperand = {is_column: Bool, leaf: Int, position: Int, affinity: value.Affinity, collation_name: Str?, literal: Int}
type ReorderPredicate = {left: ReorderOperand, right: ReorderOperand, leaves: List[Int]}
type ReorderEdge = {left: ReorderOperand, right: ReorderOperand}
type ReorderKey = {leaf: fast_expr.FExpr, joined: fast_expr.FExpr, affinity: value.Affinity, collation: value.Collation}
type ReorderStep = {leaf: Int, keys: List[ReorderKey], filters: List[fast_expr.FExpr]}
type ReorderPlan = {order: List[Int], steps: List[ReorderStep], leaf_filters: List[List[fast_expr.FExpr]], leaf_sources: List[SourcePlan], leaf_count: Int}
type FtsBinding = {source: Str, table: Str}
type FtsCachedSearch = {column: Str, expression: Str, search: fts_read.Search, rowids: Map[Bool]}
type FtsQuery = {binding: FtsBinding, index: fts_read.Index, searches: List[FtsCachedSearch]}
type FtsSubject = {table: Str, source: Str, column: Str?, rowid_expr: ast.Expr}
type FtsSearchLookup = {search: fts_read.Search, rowids: Map[Bool]}
enum FtsCallKind { FtsCallNone, FtsCallMatch, FtsCallBm25 }
const FTS_MATCH_CALL = "__xsqlite_fts5_match__"
const FTS_BM25_CALL = "__xsqlite_fts5_bm25__"
type SourceRuntime = {snapshot: cpage.Snapshot, max_payload: Int, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, subqueries: List[SubqueryEntry], outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]], working_row: List[value.Value]?, fts: FtsQuery?, temp_snapshot: cpage.Snapshot?}
type RecursiveBinding = {name: Str, columns: List[ColumnMeta]}
type RecursiveCtePlan = {columns: List[ColumnMeta], initial: List[QueryPlan], recursive: List[QueryPlan], distinct: Bool, limit: Int, offset: Int}
type BufferedRow = {keys: List[value.Value], args: List[value.Value]}
type Runner = {plan: grouping.AggregatePlan, state: aggregate.AggregateState, seen: Map[Bool], pending: List[BufferedRow], best: value.Value, has_best: Bool}
type GroupAccum = {keys: List[value.Value], source_row: List[value.Value], row_count: Int, reg_hit: Bool, runners: List[Runner]}
type StepResult = {group: GroupAccum, buffered: Int}
type ProbeValue = {fast: fast_expr.FExpr, affinity: value.Affinity, allow_null: Bool}
type IndexProbePlan = {
  index: schema.Index,
  key_parts: List[ordering.KeyPart],
  equality: List[ProbeValue],
  in_values: List[ProbeValue],
  has_range: Bool,
  lower: ProbeValue?,
  lower_inclusive: Bool,
  upper: ProbeValue?,
  upper_inclusive: Bool,
}
type ProbeAtom = {kind: Int, column: Int, fast: fast_expr.FExpr, affinity: value.Affinity, collation: value.Collation, inclusive: Bool, items: List[fast_expr.FExpr]}
type TableSourcePlan = {table: schema.Table, seek_rowid: Int?, probe: IndexProbePlan?, direction: tree.Direction, start_rowid: Int?, end_rowid: Int?, filters: List[fast_expr.FilterProgram]}
enum SourcePlan { PlanNone, PlanTable(TableSourcePlan), PlanSystem, PlanSystemTemp, PlanView(QueryPlan), PlanSubquery(QueryPlan), PlanFunction(FunctionPlan), PlanJoin(JoinPlan), PlanWorking, PlanCteRecursion(RecursiveCtePlan) }
enum CompoundMember { CompoundRoot(QueryPlan), CompoundNext(ast.CompoundOp, QueryPlan) }
type BaseTableData = {table: schema.Table}
type BaseViewData = {inner: QueryPlan}
enum SourceBase { BaseNone, BaseTable(BaseTableData), BaseSystem, BaseSystemTemp, BaseView(BaseViewData), BaseSubquery(QueryPlan), BaseFunction(FunctionPlan), BaseJoin(JoinPlan), BaseWorking, BaseCteRecursion(RecursiveCtePlan) }
type CompiledSource = {scope: relation.Scope, display_names: List[Str], needs_unique: List[Bool], has_right_full: Bool, source_name: Str?, base: SourceBase, star_all: List[join_layout.StarEntry], star_sources: List[join_layout.StarSource], subs: List[SubqueryEntry]}
enum SubqueryKind { SubqueryScalar, SubqueryExists, SubqueryIn }
type CorrelatedEntry = {value: value.Value, row_index: Int}
type CorrelatedRange = {lo: Int, hi: Int}
type CorrelatedSorted = {values: List[value.Value], rows: List[Int]}
type CorrelatedAggregate = {name: Str, argc: Int, column: Int?, fast: fast_expr.FExpr, outer_only: Bool, affinity: value.Affinity, collation: value.Collation?, explicit: Bool}
type CorrelatedTablePlan = {rows: List[List[value.Value]], filter: fast_expr.FExpr, inner_env: EnvSplit, want_count: Bool, conds: List[fast_expr.InnerComparison]?, sorted0: CorrelatedSorted?, outer_depth: Int, agg: CorrelatedAggregate?}
enum SubqueryBody { Precompute(Bool, List[List[value.Value]], failure.DbError?), Live(QueryPlan), CorrelatedTable(CorrelatedTablePlan) }
type InLeft = {affinity: value.Affinity, collation: Str?, explicit: Bool}
type InMembership = fast_expr.InMembership
type SubqueryEntry = {columns: List[ColumnMeta], body: SubqueryBody, membership: InMembership?}
type SubqueryCall = {entry: SubqueryEntry}
type SubqueryCallEnvelope = {subquery_call: SubqueryCall}
type SubqueryCallEnv = {scopes: List[relation.Scope], rows: List[List[value.Value]], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, subquery_call: SubqueryCall}
type RewrittenExpr = {expr: ast.Expr, subs: List[SubqueryEntry]}

pure merge_subs(left: List[SubqueryEntry], right: List[SubqueryEntry]) -> List[SubqueryEntry] {
  if left.len() == 0 { return right }
  if right.len() == 0 { return left }
  left + right
}
type QueryPlan = {
  columns: List[ColumnMeta],
  output: List[OutputItem],
  source: SourcePlan,
  source_scope: relation.Scope,
  source_env: EnvSplit,
  values_rows: List[List[ast.Expr]]?,
  filter: ast.Expr?,
  having: ast.Expr?,
  group: grouping.GroupPlan?,
  parameter_base: Int,
  window_base: Int,
  windows: List[window_support.WindowPassPlan],
  distinct: Bool,
  order_keys: List[OrderKeyPlan],
  sort_keys: List[sort.SortKey],
  sort_limit: Int,
  limit: Int,
  offset: Int,
  parameters: List[value.Value],
  facts: relation.Facts,
  limits: transaction.Limits,
  max_payload: Int,
  snapshot: cpage.Snapshot,
  temp_snapshot: cpage.Snapshot?,
  subqueries: List[SubqueryEntry],
  result_exprs: List[ast.Expr],
  result_has_collation: List[Bool],
  compound_members: List[CompoundMember]?,
  fts: FtsQuery?,
  dropped_order: Bool,
}
type CompileContext = {schema: schema.Schema, snapshot: cpage.Snapshot, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, max_payload: Int, outer_scopes: List[relation.Scope], depth: Int, probe: Bool, view_stack: List[Str], aliases: List[AliasValue], ctes: cte.CteScopeRef, cte_stack: List[Str], recursive_binding: RecursiveBinding?, temp: TempScope}
type CompiledOutput = {columns: List[ColumnMeta], has_collation: List[Bool], items: List[OutputItem], aliases: List[AliasBinding], named_outputs: List[AliasBinding], subs: List[SubqueryEntry]}
type CompiledWindowPass = {pass: window_support.WindowPassPlan, subs: List[SubqueryEntry]}
type OrderCompiled = {keys: List[OrderKeyPlan], sort_keys: List[sort.SortKey], subs: List[SubqueryEntry]}
type LimitsCompiled = {limit: Int, offset: Int}
type StarPart = {columns: List[ColumnMeta], items: List[OutputItem]}
enum ProjItem { ProjColumn(Int), ProjFast(fast_expr.FExpr), ProjGeneric(ast.Expr), ProjGroupKey(Int) }
enum KeyItem { KeyOut(Int), KeyFast(fast_expr.FExpr), KeyGen(ast.Expr) }
type CollInfo = {kind: value.Collation, explicit: Bool, has: Bool}
type PeeledOrdinal = {core: ast.Expr, has_collate: Bool, collation: Str?}
enum ColumnResolution { ColumnFound(Int, Int, Bool), ColumnString, ColumnMissing }
enum SourceChoice { ChoiceNone, ChoiceTable(schema.Table), ChoiceView(schema.View, Bool), ChoiceSystem, ChoiceSystemTemp }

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
  let folded = ascii_fold(name)
  folded == "rowid" or folded == "_rowid_" or folded == "oid"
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
    if column.source == null { return false }
    return ident_eq(column.source ?? "", reference.table ?? "")
  }
  true
}

pure parse_collation(name: Str) -> Result[value.Collation, failure.DbError] {
  subquery.parse_collation(name)
}

pure empty_scope() -> relation.Scope {
  relation.Scope(columns: [])
}

pure make_env_split(scope: relation.Scope) -> EnvSplit {
  var visible: List[relation.ScopeColumn] = []
  var hidden_columns: List[relation.ScopeColumn] = []
  var visible_indices: List[Int] = []
  var hidden_indices: List[Int] = []
  var index = 0
  while index < scope.columns.len() {
    let column = scope.columns[index]
    if column.hidden {
      hidden_columns += [column]
      hidden_indices += [index]
    } else {
      visible += [column]
      visible_indices += [index]
    }
    index += 1
  }
  if hidden_columns.len() == 0 {
    let scopes: List[relation.Scope] = [scope]
    EnvSplit(scopes: scopes, groups: [], identity: true)
  } else {
    let scopes: List[relation.Scope] = [relation.Scope(columns: visible), relation.Scope(columns: hidden_columns)]
    let groups: List[List[Int]] = [visible_indices, hidden_indices]
    EnvSplit(scopes: scopes, groups: groups, identity: false)
  }
}

pure env_split_rows(split: EnvSplit, row: List[value.Value]) -> List[List[value.Value]] {
  if split.identity {
    let rows: List[List[value.Value]] = [row]
    rows
  } else {
    var rows: List[List[value.Value]] = []
    for group in split.groups {
      var values: List[value.Value] = []
      for position in group {
        values += [row[position]]
      }
      rows += [values]
    }
    rows
  }
}

pure scope_star_entries(scope: relation.Scope, source_name: Str) -> List[join_layout.StarEntry] {
  var entries: List[join_layout.StarEntry] = []
  var index = 0
  while index < scope.columns.len() {
    let column = scope.columns[index]
    if !column.hidden and !column.rowid {
      entries += [join_layout.StarEntry(name: column.name, key_name: column.name, source: source_name, affinity: column.affinity, collation: column.collation, value_index: index, needs_unique: false)]
    }
    index += 1
  }
  entries
}

pure scope_display_names(scope: relation.Scope) -> List[Str] {
  var names: List[Str] = []
  for column in scope.columns {
    names += [column.name]
  }
  names
}

pure false_flags(count: Int) -> List[Bool] {
  var out: List[Bool] = []
  var index = 0
  while index < count {
    out += [false]
    index += 1
  }
  out
}

pure count_visible_scope_name(scope: relation.Scope, name: Str) -> Int {
  var count = 0
  for column in scope.columns {
    if !column.hidden and !column.rowid and ident_eq(column.name, name) {
      count += 1
    }
  }
  count
}

pure resolve_column_ref(reference: ast.ColumnRef, scopes: List[relation.Scope]) -> Result[ColumnResolution, failure.DbError] {
  let schema_ok = if reference.schema != null { ident_eq(reference.schema ?? "", "main") } else { true }
  if schema_ok {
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
        let usable = reference.table != null or !column.hidden
        if usable and column_qualifies(column, reference) {
          if column.rowid {
            if is_rowid_name(reference.name) or ident_eq(column.name, reference.name) {
              rowid_index = index
              rowid_count += 1
            }
          } else if ident_eq(column.name, reference.name) {
            real_index = index
            real_count += 1
          }
        }
        index += 1
      }
      if real_count == 1 {
        return Ok(ColumnFound(depth, real_index, false))
      }
      if real_count > 1 {
        return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
      }
      if rowid_count == 1 {
        return Ok(ColumnFound(depth, rowid_index, true))
      }
      if rowid_count > 1 {
        return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
      }
      depth += 1
    }
  }
  if reference.double_quoted and reference.table == null and reference.schema == null {
    return Ok(ColumnString)
  }
  Ok(ColumnMissing)
}

pure binary_allows_row(op: ast.BinaryOp) -> Bool {
  match op {
    ast.Less => true,
    ast.LessEqual => true,
    ast.Greater => true,
    ast.GreaterEqual => true,
    ast.Equal => true,
    ast.NotEqual => true,
    ast.Is => true,
    ast.IsNot => true,
    else => false,
  }
}

pure compiled_row_width(expr: ast.Expr) -> Int {
  match expr {
    ast.RowValue(items) => items.len(),
    else => {
      let marker = subquery.scalar_marker(expr)
      if marker != null { return (marker ?? subquery.ScalarMarker(index: 0, affinity: value.NoAffinity, width: 1)).width }
      1
    },
  }
}

pure in_table_select(table: ast.TableName) -> ast.Select {
  let source: ast.Source = ast.FromTable(ast.TableSource(table: table, alias: null, hint: ast.AnyIndex))
  let columns: List[ast.OutputColumn] = [ast.AllColumns]
  let core = ast.SelectCore(distinct: false, columns: columns, source: source, filter: null, group_by: [], having: null, windows: [])
  ast.Select(with_clause: null, body: ast.Core(core), order_by: [], limit: null, offset: null)
}

pure find_alias_value(items: List[AliasValue], name: Str) -> AliasValue? {
  for item in items {
    if ident_eq(item.name, name) {
      let out: AliasValue? = item
      return out
    }
  }
  null
}

pure merge_alias_values(inner: List[AliasValue], outer: List[AliasValue]) -> List[AliasValue] {
  var out = inner
  for item in outer {
    if find_alias_value(out, item.name) == null {
      out += [item]
    }
  }
  out
}

pure qualify_alias_column(reference: ast.ColumnRef, scopes: List[relation.Scope]) -> ast.Expr {
  match resolve_column_ref(reference, scopes) {
    Ok(found) => match found {
      ColumnFound(depth, position, _) => {
        let column = scopes[depth].columns[position]
        if column.source != null and reference.table == null {
          ast.Column(ast.ColumnRef(schema: null, table: column.source, name: reference.name, double_quoted: reference.double_quoted))
        } else {
          ast.Column(reference)
        }
      },
      else => ast.Column(reference),
    },
    Err(_) => ast.Column(reference),
  }
}

pure qualify_alias_expr(expr: ast.Expr, scopes: List[relation.Scope]) -> ast.Expr {
  match expr {
    ast.Column(reference) => qualify_alias_column(reference, scopes),
    ast.Unary(op, inner) => ast.Unary(op, qualify_alias_expr(inner, scopes)),
    ast.Binary(op, left, right) => ast.Binary(op, qualify_alias_expr(left, scopes), qualify_alias_expr(right, scopes)),
    ast.Pattern(test) => {
      var escape_expr: ast.Expr? = null
      if test.escape != null { escape_expr = qualify_alias_expr(test.escape ?? ast.Literal(value.SqlNull), scopes) }
      ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: qualify_alias_expr(test.subject, scopes), pattern: qualify_alias_expr(test.pattern, scopes), escape: escape_expr))
    },
    ast.Between(range) => ast.Between(ast.RangeTest(negated: range.negated, subject: qualify_alias_expr(range.subject, scopes), low: qualify_alias_expr(range.low, scopes), high: qualify_alias_expr(range.high, scopes))),
    ast.In(test) => {
      let subject = qualify_alias_expr(test.subject, scopes)
      match test.source {
        ast.InList(items) => {
          var out: List[ast.Expr] = []
          for item in items { out += [qualify_alias_expr(item, scopes)] }
          ast.In(ast.InTest(negated: test.negated, subject: subject, source: ast.InList(out)))
        },
        ast.InSelect(select) => ast.In(ast.InTest(negated: test.negated, subject: subject, source: ast.InSelect(select))),
        ast.InTable(table) => ast.In(ast.InTest(negated: test.negated, subject: subject, source: ast.InTable(table))),
      }
    },
    ast.Collate(inner, name) => ast.Collate(qualify_alias_expr(inner, scopes), name),
    ast.Cast(inner, name) => ast.Cast(qualify_alias_expr(inner, scopes), name),
    ast.Case(node) => {
      var subject: ast.Expr? = null
      if node.subject != null { subject = qualify_alias_expr(node.subject ?? ast.Literal(value.SqlNull), scopes) }
      var arms: List[ast.CaseArm] = []
      for arm in node.arms {
        arms += [ast.CaseArm(condition: qualify_alias_expr(arm.condition, scopes), result: qualify_alias_expr(arm.result, scopes))]
      }
      var otherwise: ast.Expr? = null
      if node.otherwise != null { otherwise = qualify_alias_expr(node.otherwise ?? ast.Literal(value.SqlNull), scopes) }
      ast.Case(ast.CaseExpr(subject: subject, arms: arms, otherwise: otherwise))
    },
    ast.Function(call) => {
      var args: List[ast.Expr] = []
      for arg in call.args { args += [qualify_alias_expr(arg, scopes)] }
      var order_by: List[ast.OrderTerm] = []
      for term in call.order_by { order_by += [ast.OrderTerm(expr: qualify_alias_expr(term.expr, scopes), descending: term.descending, nulls_first: term.nulls_first)] }
      var filter_expr: ast.Expr? = null
      if call.filter != null { filter_expr = qualify_alias_expr(call.filter ?? ast.Literal(value.SqlNull), scopes) }
      ast.Function(ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args, order_by: order_by, filter: filter_expr, over: call.over))
    },
    ast.RowValue(items) => {
      var out: List[ast.Expr] = []
      for item in items { out += [qualify_alias_expr(item, scopes)] }
      ast.RowValue(out)
    },
    ast.Raise(action, payload) => {
      var new_payload: ast.Expr? = null
      if payload != null { new_payload = qualify_alias_expr(payload ?? ast.Literal(value.SqlNull), scopes) }
      ast.Raise(action, new_payload)
    },
    else => expr,
  }
}

pure alias_values(bindings: List[AliasBinding], items: List[OutputItem], source_scope: relation.Scope, outer_scopes: List[relation.Scope]) -> List[AliasValue] {
  var out: List[AliasValue] = []
  let scopes = [source_scope] + outer_scopes
  for binding in bindings {
    var expr = alias_value_expr(binding, items, source_scope)
    if binding.raw != null { expr = binding.raw ?? expr }
    let qualified = qualify_alias_expr(expr, scopes)
    if find_alias_value(out, binding.name) == null {
      out += [AliasValue(name: binding.name, expr: qualified)]
    }
  }
  out
}

pure is_null_literal(expr: ast.Expr) -> Bool {
  match expr {
    ast.Literal(value.SqlNull) => true,
    else => false,
  }
}

pure fts_table_for_source(schema_value: schema.Schema, source: Str) -> schema.Table? {
  match schema_value.tables.get(ascii_fold(source)) {
    Ok(table) => if table.root_page == 0 {
      let found: schema.Table? = table
      found
    } else {
      null
    },
    Err(_) => null,
  }
}

pure canonical_column_name(table: schema.Table, name: Str) -> Str? {
  for column in table.columns {
    if ident_eq(column.definition.name, name) {
      let found: Str? = column.definition.name
      return found
    }
  }
  null
}

pure fts_rowid_expr(scope: relation.Scope, source: Str) -> ast.Expr? {
  for column in scope.columns {
    if column.rowid and ident_eq(column.source ?? "", source) {
      let expr: ast.Expr = ast.Column(ast.ColumnRef(schema: null, table: column.source, name: column.name, double_quoted: false))
      return expr
    }
  }
  null
}

pure scope_has_source(scope: relation.Scope, source: Str) -> Bool {
  for column in scope.columns {
    if ident_eq(column.source ?? "", source) { return true }
  }
  false
}

pure resolve_fts_subject(subject: ast.Expr, scopes: List[relation.Scope], schema_value: schema.Schema) -> Result[FtsSubject?, failure.DbError] {
  match subject {
    ast.Column(_) => {},
    else => { return Ok(null) },
  }
  let reference = match subject {
    ast.Column(ref) => ref,
    else => ast.ColumnRef(schema: null, table: null, name: "", double_quoted: false),
  }
  if reference.schema != null and !ident_eq(reference.schema ?? "", "main") {
    return Ok(null)
  }
  for scope in scopes {
    if reference.table != null {
      let source = reference.table ?? ""
      if scope_has_source(scope, source) {
        let table_opt = fts_table_for_source(schema_value, source)
        if table_opt != null {
          let table = table_opt ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
          let rowid_opt = fts_rowid_expr(scope, source)
          if rowid_opt != null {
            var column_name: Str? = null
            if ident_eq(reference.name, table.name) or ident_eq(reference.name, source) {
              column_name = null
            } else {
              column_name = canonical_column_name(table, reference.name)
            }
            if ident_eq(reference.name, table.name) or ident_eq(reference.name, source) or column_name != null {
              let subject_value = FtsSubject(table: table.name, source: source, column: column_name, rowid_expr: rowid_opt ?? ast.Literal(value.SqlNull))
              return Ok(subject_value)
            }
          }
        }
      }
    } else {
      let named_source = reference.name
      let source_table = fts_table_for_source(schema_value, named_source)
      if source_table != null and scope_has_source(scope, named_source) {
        let table = source_table ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
        let rowid_opt = fts_rowid_expr(scope, named_source)
        if rowid_opt != null {
          let subject_value = FtsSubject(table: table.name, source: named_source, column: null, rowid_expr: rowid_opt ?? ast.Literal(value.SqlNull))
          return Ok(subject_value)
        }
      }
      for column in scope.columns {
        if !column.rowid and ident_eq(column.name, reference.name) {
          let source = column.source ?? ""
          let table_opt = fts_table_for_source(schema_value, source)
          if table_opt != null {
            let table = table_opt ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
            let canonical = canonical_column_name(table, reference.name)
            if canonical != null {
              let rowid_opt = fts_rowid_expr(scope, source)
              if rowid_opt != null {
                let subject_value = FtsSubject(table: table.name, source: source, column: canonical, rowid_expr: rowid_opt ?? ast.Literal(value.SqlNull))
                return Ok(subject_value)
              }
            }
          }
        }
      }
    }
  }
  Ok(null)
}

pure compose_fts_expression(column: Str, expression: Str) -> Str {
  if column == "" { expression } else { "{" + column + "}:(" + expression + ")" }
}

proc add_fts_search(index: fts_read.Index, column: Str, expression: Str, existing: List[FtsCachedSearch], limits: transaction.Limits) -> Result[List[FtsCachedSearch], failure.DbError] {
  for entry in existing {
    if entry.column == column and entry.expression == expression {
      return Ok(existing)
    }
  }
  let composed = compose_fts_expression(column, expression)
  let found = fts_read.search(index, composed, limits)?
  var rowids: Map[Bool] = {}
  for hit in found.hits {
    rowids[f"{hit.rowid}"] = true
  }
  Ok(existing + [FtsCachedSearch(column: column, expression: expression, search: found, rowids: rowids)])
}

proc collect_fts_searches(index: fts_read.Index, table_name: Str, expr: ast.Expr, existing: List[FtsCachedSearch], limits: transaction.Limits) -> Result[List[FtsCachedSearch], failure.DbError] {
  match expr {
    ast.Function(call) => {
      let call_args: List[ast.Expr] = call.args
      var found = existing
      if call.name == FTS_MATCH_CALL and call_args.len() == 4 {
        var same_table = false
        match call_args[0] {
          ast.Literal(value.SqlText(data)) => {
            if ident_eq(data.decode_lossy(), table_name) { same_table = true }
          },
          else => {},
        }
        if same_table {
          var column = ""
          match call_args[1] {
            ast.Literal(value.SqlText(data)) => { column = data.decode_lossy() },
            else => {},
          }
          match call_args[3] {
            ast.Literal(value.SqlText(data)) => {
              found = add_fts_search(index, column, data.decode_lossy(), found, limits)?
            },
            ast.Literal(value.SqlNull) => {
              return Err(failure.DbError.Sql(message: "fts5: syntax error near \"\""))
            },
            else => {},
          }
        }
      }
      for arg in call_args {
        found = collect_fts_searches(index, table_name, arg, found, limits)?
      }
      for term in call.order_by {
        found = collect_fts_searches(index, table_name, term.expr, found, limits)?
      }
      if call.filter != null {
        found = collect_fts_searches(index, table_name, call.filter ?? ast.Literal(value.SqlNull), found, limits)?
      }
      Ok(found)
    },
    ast.Unary(_, inner) => collect_fts_searches(index, table_name, inner, existing, limits),
    ast.Binary(_, left, right) => {
      let left_done = collect_fts_searches(index, table_name, left, existing, limits)?
      collect_fts_searches(index, table_name, right, left_done, limits)
    },
    ast.Pattern(test) => {
      var found = collect_fts_searches(index, table_name, test.subject, existing, limits)?
      found = collect_fts_searches(index, table_name, test.pattern, found, limits)?
      if test.escape != null {
        found = collect_fts_searches(index, table_name, test.escape ?? ast.Literal(value.SqlNull), found, limits)?
      }
      Ok(found)
    },
    ast.Between(range) => {
      var found = collect_fts_searches(index, table_name, range.subject, existing, limits)?
      found = collect_fts_searches(index, table_name, range.low, found, limits)?
      collect_fts_searches(index, table_name, range.high, found, limits)
    },
    ast.In(test) => {
      let found = collect_fts_searches(index, table_name, test.subject, existing, limits)?
      match test.source {
        ast.InList(items) => {
          var current = found
          for item in items {
            current = collect_fts_searches(index, table_name, item, current, limits)?
          }
          Ok(current)
        },
        else => Ok(found),
      }
    },
    ast.Collate(inner, _) => collect_fts_searches(index, table_name, inner, existing, limits),
    ast.Cast(inner, _) => collect_fts_searches(index, table_name, inner, existing, limits),
    ast.Case(node) => {
      var found = existing
      if node.subject != null {
        found = collect_fts_searches(index, table_name, node.subject ?? ast.Literal(value.SqlNull), found, limits)?
      }
      for arm in node.arms {
        found = collect_fts_searches(index, table_name, arm.condition, found, limits)?
        found = collect_fts_searches(index, table_name, arm.result, found, limits)?
      }
      if node.otherwise != null {
        found = collect_fts_searches(index, table_name, node.otherwise ?? ast.Literal(value.SqlNull), found, limits)?
      }
      Ok(found)
    },
    ast.RowValue(items) => {
      var found = existing
      for item in items {
        found = collect_fts_searches(index, table_name, item, found, limits)?
      }
      Ok(found)
    },
    ast.Raise(_, payload) => {
      if payload == null { return Ok(existing) }
      collect_fts_searches(index, table_name, payload ?? ast.Literal(value.SqlNull), existing, limits)
    },
    else => Ok(existing),
  }
}

pure fts_call_kind(expr: ast.Expr) -> FtsCallKind {
  match expr {
    ast.Function(call) => {
      if call.name == FTS_MATCH_CALL { return FtsCallMatch }
      if call.name == FTS_BM25_CALL { return FtsCallBm25 }
      FtsCallNone
    },
    else => FtsCallNone,
  }
}

pure expr_has_fts_call(expr: ast.Expr) -> Bool {
  match expr {
    ast.Function(call) => {
      if call.name == FTS_MATCH_CALL or call.name == FTS_BM25_CALL { return true }
      for arg in call.args {
        if expr_has_fts_call(arg) { return true }
      }
      for term in call.order_by {
        if expr_has_fts_call(term.expr) { return true }
      }
      if call.filter != null and expr_has_fts_call(call.filter ?? ast.Literal(value.SqlNull)) { return true }
      false
    },
    ast.Unary(_, inner) => expr_has_fts_call(inner),
    ast.Binary(_, left, right) => expr_has_fts_call(left) or expr_has_fts_call(right),
    ast.Pattern(test) => {
      if expr_has_fts_call(test.subject) or expr_has_fts_call(test.pattern) { return true }
      if test.escape != null and expr_has_fts_call(test.escape ?? ast.Literal(value.SqlNull)) { return true }
      false
    },
    ast.Between(range) => expr_has_fts_call(range.subject) or expr_has_fts_call(range.low) or expr_has_fts_call(range.high),
    ast.In(test) => {
      if expr_has_fts_call(test.subject) { return true }
      match test.source {
        ast.InList(items) => {
          for item in items {
            if expr_has_fts_call(item) { return true }
          }
          false
        },
        else => false,
      }
    },
    ast.Collate(inner, _) => expr_has_fts_call(inner),
    ast.Cast(inner, _) => expr_has_fts_call(inner),
    ast.Case(node) => {
      if node.subject != null and expr_has_fts_call(node.subject ?? ast.Literal(value.SqlNull)) { return true }
      for arm in node.arms {
        if expr_has_fts_call(arm.condition) or expr_has_fts_call(arm.result) { return true }
      }
      if node.otherwise != null and expr_has_fts_call(node.otherwise ?? ast.Literal(value.SqlNull)) { return true }
      false
    },
    ast.RowValue(items) => {
      for item in items {
        if expr_has_fts_call(item) { return true }
      }
      false
    },
    ast.Raise(_, payload) => {
      if payload == null { return false }
      expr_has_fts_call(payload ?? ast.Literal(value.SqlNull))
    },
    else => false,
  }
}

proc compile_expr(ctx: CompileContext, base: Int, expr: ast.Expr, scopes: List[relation.Scope], allow_aggregate: Bool, allow_row: Bool) -> Result[RewrittenExpr, failure.DbError] {
  if subquery.is_marker(expr) {
    return Ok(RewrittenExpr(expr: expr, subs: []))
  }
  let full = scopes + ctx.outer_scopes
  match expr {
    ast.Literal(_) => Ok(RewrittenExpr(expr: expr, subs: [])),
    ast.Boolean(_) => Ok(RewrittenExpr(expr: expr, subs: [])),
    ast.Parameter(_) => Ok(RewrittenExpr(expr: expr, subs: [])),
    ast.Column(reference) => {
      let resolved = resolve_column_ref(reference, full)?
      match resolved {
        ColumnFound(_, _, _) => Ok(RewrittenExpr(expr: expr, subs: [])),
        else => {
          if reference.schema == null and reference.table == null {
            let alias = find_alias_value(ctx.aliases, reference.name)
            if alias != null {
              let chosen = alias ?? AliasValue(name: "", expr: ast.Literal(value.SqlNull))
              let alias_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: ctx.outer_scopes, depth: ctx.depth, probe: ctx.probe, view_stack: ctx.view_stack, aliases: [], ctes: ctx.ctes, cte_stack: ctx.cte_stack, recursive_binding: ctx.recursive_binding, temp: ctx.temp)
              return compile_expr(alias_ctx, base, chosen.expr, [], allow_aggregate, allow_row)
            }
          }
          match resolved {
            ColumnString => Ok(RewrittenExpr(expr: expr, subs: [])),
            else => Err(failure.DbError.Sql(message: "no such column: " + column_display(reference))),
          }
        },
      }
    },
    ast.Unary(op, inner) => {
      let compiled = compile_expr(ctx, base, inner, scopes, allow_aggregate, false)?
      Ok(RewrittenExpr(expr: ast.Unary(op, compiled.expr), subs: compiled.subs))
    },
    ast.Binary(op, left, right) => {
      let scalar_is_test = (op == ast.Is or op == ast.IsNot) and (is_null_literal(left) or is_null_literal(right) or subquery.truth_literal(right) != null)
      let row_context = binary_allows_row(op) and !scalar_is_test
      let left_compiled = compile_expr(ctx, base, left, scopes, allow_aggregate, row_context)?
      let right_compiled = compile_expr(ctx, base + left_compiled.subs.len(), right, scopes, allow_aggregate, row_context)?
      let subs = merge_subs(left_compiled.subs, right_compiled.subs)
      Ok(RewrittenExpr(expr: ast.Binary(op, left_compiled.expr, right_compiled.expr), subs: subs))
    },
    ast.Pattern(test) => {
      if test.op == ast.Match {
        let target_opt = resolve_fts_subject(test.subject, full, ctx.schema)?
        if target_opt == null {
          return Err(failure.DbError.Sql(message: "unable to use function MATCH in the requested context"))
        }
        let target = target_opt ?? FtsSubject(table: "", source: "", column: null, rowid_expr: ast.Literal(value.SqlNull))
        let pattern = compile_expr(ctx, base, test.pattern, scopes, allow_aggregate, false)?
        let column_literal = if target.column == null {
          ast.Literal(value.SqlNull)
        } else {
          ast.Literal(value.SqlText(bytes.from_text(target.column ?? "")))
        }
        let call = ast.Function(ast.FunctionCall(name: FTS_MATCH_CALL, distinct: false, star: false, args: [ast.Literal(value.SqlText(bytes.from_text(target.table))), column_literal, target.rowid_expr, pattern.expr], order_by: [], filter: null, over: null))
        if test.negated {
          let negated: ast.Expr = ast.Unary(ast.LogicalNot, call)
          return Ok(RewrittenExpr(expr: negated, subs: pattern.subs))
        }
        return Ok(RewrittenExpr(expr: call, subs: pattern.subs))
      }
      let subject = compile_expr(ctx, base, test.subject, scopes, allow_aggregate, false)?
      let pattern = compile_expr(ctx, base + subject.subs.len(), test.pattern, scopes, allow_aggregate, false)?
      var subs = subject.subs + pattern.subs
      var escape_expr: ast.Expr? = null
      if test.escape != null {
        let escape_compiled = compile_expr(ctx, base + subs.len(), test.escape ?? ast.Literal(value.SqlNull), scopes, allow_aggregate, false)?
        subs = subs + escape_compiled.subs
        escape_expr = escape_compiled.expr
      }
      let rebuilt = ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: subject.expr, pattern: pattern.expr, escape: escape_expr))
      Ok(RewrittenExpr(expr: rebuilt, subs: subs))
    },
    ast.Between(range) => {
      let subject = compile_expr(ctx, base, range.subject, scopes, allow_aggregate, true)?
      let low = compile_expr(ctx, base + subject.subs.len(), range.low, scopes, allow_aggregate, true)?
      let high = compile_expr(ctx, base + subject.subs.len() + low.subs.len(), range.high, scopes, allow_aggregate, true)?
      let subs = merge_subs(merge_subs(subject.subs, low.subs), high.subs)
      let rebuilt = ast.Between(ast.RangeTest(negated: range.negated, subject: subject.expr, low: low.expr, high: high.expr))
      Ok(RewrittenExpr(expr: rebuilt, subs: subs))
    },
    ast.In(test) => {
      match test.source {
        ast.InList(items) => {
          let subject = compile_expr(ctx, base, test.subject, scopes, allow_aggregate, false)?
          var subs = subject.subs
          var rebuilt_items: List[ast.Expr] = []
          for item in items {
            let compiled = compile_expr(ctx, base + subs.len(), item, scopes, allow_aggregate, false)?
            subs = subs + compiled.subs
            rebuilt_items += [compiled.expr]
          }
          let rebuilt = ast.In(ast.InTest(negated: test.negated, subject: subject.expr, source: ast.InList(rebuilt_items)))
          Ok(RewrittenExpr(expr: rebuilt, subs: subs))
        },
        ast.InSelect(select) => {
          let subject = compile_expr(ctx, base, test.subject, scopes, allow_aggregate, true)?
          if ctx.probe {
            let child_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: full, depth: ctx.depth + 1, probe: true, view_stack: ctx.view_stack, aliases: ctx.aliases, ctes: ctx.ctes, cte_stack: ctx.cte_stack, recursive_binding: null, temp: ctx.temp)
            if child_ctx.depth > ctx.limits.expression_depth {
              return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "subquery nesting exceeds the expression depth limit"))
            }
            let _ = compile_select_with(child_ctx, select)?
            let rebuilt = ast.In(ast.InTest(negated: test.negated, subject: subject.expr, source: ast.InSelect(select)))
            return Ok(RewrittenExpr(expr: rebuilt, subs: []))
          }
          let in_left_opt = in_left_from_expr(subject.expr, full)
          let entry = build_subquery_entry(ctx, select, full, SubqueryIn, in_left_opt)?
          let expected = compiled_row_width(subject.expr)
          let actual = entry.columns.len()
          if actual != expected {
            return Err(failure.DbError.Sql(message: f"sub-select returns {actual} columns - expected {expected}"))
          }
          let index = base + subject.subs.len()
          let meta = subquery.syntactic_collation(expr)
          let marker = subquery.make_in_marker(subject.expr, index, test.negated, meta)
          Ok(RewrittenExpr(expr: marker, subs: subject.subs + [entry]))
        },
        ast.InTable(table) => {
          let subject = compile_expr(ctx, base, test.subject, scopes, allow_aggregate, true)?
          let select_ast = in_table_select(table)
          if ctx.probe {
            let child_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: full, depth: ctx.depth + 1, probe: true, view_stack: ctx.view_stack, aliases: ctx.aliases, ctes: ctx.ctes, cte_stack: ctx.cte_stack, recursive_binding: null, temp: ctx.temp)
            if child_ctx.depth > ctx.limits.expression_depth {
              return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "subquery nesting exceeds the expression depth limit"))
            }
            let _ = compile_select_with(child_ctx, select_ast)?
            let rebuilt = ast.In(ast.InTest(negated: test.negated, subject: subject.expr, source: ast.InTable(table)))
            return Ok(RewrittenExpr(expr: rebuilt, subs: []))
          }
          let in_left_opt = in_left_from_expr(subject.expr, full)
          let entry = build_subquery_entry(ctx, select_ast, full, SubqueryIn, in_left_opt)?
          let expected = compiled_row_width(subject.expr)
          let actual = entry.columns.len()
          if actual != expected {
            return Err(failure.DbError.Sql(message: f"sub-select returns {actual} columns - expected {expected}"))
          }
          let index = base + subject.subs.len()
          let meta = subquery.syntactic_collation(expr)
          let marker = subquery.make_in_marker(subject.expr, index, test.negated, meta)
          Ok(RewrittenExpr(expr: marker, subs: subject.subs + [entry]))
        },
      }
    },
    ast.Collate(inner, name) => {
      let _ = parse_collation(name)?
      let compiled = compile_expr(ctx, base, inner, scopes, allow_aggregate, allow_row)?
      Ok(RewrittenExpr(expr: ast.Collate(compiled.expr, name), subs: compiled.subs))
    },
    ast.Cast(inner, declared) => {
      let compiled = compile_expr(ctx, base, inner, scopes, allow_aggregate, false)?
      Ok(RewrittenExpr(expr: ast.Cast(compiled.expr, declared), subs: compiled.subs))
    },
    ast.Case(node) => {
      var subs: List[SubqueryEntry] = []
      var subject_expr: ast.Expr? = null
      let subject_allowed = node.subject != null
      if node.subject != null {
        let compiled = compile_expr(ctx, base, node.subject ?? ast.Literal(value.SqlNull), scopes, allow_aggregate, true)?
        subs = subs + compiled.subs
        subject_expr = compiled.expr
      }
      var arms: List[ast.CaseArm] = []
      for arm in node.arms {
        let condition = compile_expr(ctx, base + subs.len(), arm.condition, scopes, allow_aggregate, subject_allowed)?
        subs = subs + condition.subs
        let result = compile_expr(ctx, base + subs.len(), arm.result, scopes, allow_aggregate, false)?
        subs = subs + result.subs
        arms += [ast.CaseArm(condition: condition.expr, result: result.expr)]
      }
      var otherwise_expr: ast.Expr? = null
      if node.otherwise != null {
        let compiled = compile_expr(ctx, base + subs.len(), node.otherwise ?? ast.Literal(value.SqlNull), scopes, allow_aggregate, false)?
        subs = subs + compiled.subs
        otherwise_expr = compiled.expr
      }
      let rebuilt = ast.Case(ast.CaseExpr(subject: subject_expr, arms: arms, otherwise: otherwise_expr))
      Ok(RewrittenExpr(expr: rebuilt, subs: subs))
    },
    ast.Function(call) => compile_function_expr(ctx, base, call, scopes, allow_aggregate),
    ast.Exists(select) => {
      if ctx.probe {
        let child_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: full, depth: ctx.depth + 1, probe: true, view_stack: ctx.view_stack, aliases: ctx.aliases, ctes: ctx.ctes, cte_stack: ctx.cte_stack, recursive_binding: null, temp: ctx.temp)
        if child_ctx.depth > ctx.limits.expression_depth {
          return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "subquery nesting exceeds the expression depth limit"))
        }
        let _ = compile_select_with(child_ctx, select)?
        return Ok(RewrittenExpr(expr: expr, subs: []))
      }
      let entry = build_subquery_entry(ctx, select, full, SubqueryExists, null)?
      let marker = subquery.make_exists_marker(base)
      Ok(RewrittenExpr(expr: marker, subs: [entry]))
    },
    ast.Scalar(select) => {
      if ctx.probe {
        let child_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: full, depth: ctx.depth + 1, probe: true, view_stack: ctx.view_stack, aliases: ctx.aliases, ctes: ctx.ctes, cte_stack: ctx.cte_stack, recursive_binding: null, temp: ctx.temp)
        if child_ctx.depth > ctx.limits.expression_depth {
          return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "subquery nesting exceeds the expression depth limit"))
        }
        let _ = compile_select_with(child_ctx, select)?
        return Ok(RewrittenExpr(expr: expr, subs: []))
      }
      let entry = build_subquery_entry(ctx, select, full, SubqueryScalar, null)?
      let width = entry.columns.len()
      if width != 1 and !allow_row {
        return Err(failure.DbError.Sql(message: f"sub-select returns {width} columns - expected 1"))
      }
      let result_affinity = if width == 1 { entry.columns[0].affinity } else { value.NoAffinity }
      let marker = subquery.make_scalar_marker(base, result_affinity, width)
      Ok(RewrittenExpr(expr: marker, subs: [entry]))
    },
    ast.RowValue(items) => {
      var subs: List[SubqueryEntry] = []
      var rebuilt: List[ast.Expr] = []
      for item in items {
        let compiled = compile_expr(ctx, base + subs.len(), item, scopes, allow_aggregate, false)?
        subs = subs + compiled.subs
        rebuilt += [compiled.expr]
      }
      Ok(RewrittenExpr(expr: ast.RowValue(rebuilt), subs: subs))
    },
    ast.Raise(_, _) => Err(failure.DbError.Sql(message: "RAISE() may only be used within a trigger-program")),
  }
}

proc compile_function_expr(ctx: CompileContext, base: Int, call: ast.FunctionCall, scopes: List[relation.Scope], allow_aggregate: Bool) -> Result[RewrittenExpr, failure.DbError] {
  if call.args.len() > 1000 {
    return Err(failure.DbError.Sql(message: "too many arguments on function " + call.name))
  }
  if call.over != null {
    return Err(failure.DbError.Sql(message: f"misuse of window function {call.name}()"))
  }
  if ascii_fold(call.name) == "bm25" {
    let bm25_args: List[ast.Expr] = call.args
    if call.star or call.distinct or call.order_by.len() > 0 or call.filter != null {
      return Err(failure.DbError.Sql(message: f"wrong number of arguments to function {call.name}()"))
    }
    if bm25_args.len() == 0 {
      return Err(failure.DbError.Sql(message: f"wrong number of arguments to function {call.name}()"))
    }
    if bm25_args.len() > 1 {
      return Err(failure.DbError.Unsupported(feature: "fts5-bm25-weights", message: "bm25() column weights are not supported"))
    }
    let target_opt = resolve_fts_subject(bm25_args[0], scopes + ctx.outer_scopes, ctx.schema)?
    if target_opt == null {
      return Err(failure.DbError.Sql(message: "unable to use function bm25 in the requested context"))
    }
    let target = target_opt ?? FtsSubject(table: "", source: "", column: null, rowid_expr: ast.Literal(value.SqlNull))
    if target.column != null {
      return Err(failure.DbError.Sql(message: "unable to use function bm25 in the requested context"))
    }
    let call_expr = ast.Function(ast.FunctionCall(name: FTS_BM25_CALL, distinct: false, star: false, args: [ast.Literal(value.SqlText(bytes.from_text(target.table))), target.rowid_expr], order_by: [], filter: null, over: null))
    return Ok(RewrittenExpr(expr: call_expr, subs: []))
  }
  let kind = function_dispatch.classify_call(call.name, call.args.len())
  match kind {
    function_dispatch.CallJson => {
      let _ = function_dispatch.check_json_call(call.name, call.args.len())?
      if call.filter != null {
        return Err(failure.DbError.Sql(message: f"FILTER may not be used with non-aggregate {call.name}()"))
      }
      var subs: List[SubqueryEntry] = []
      var args: List[ast.Expr] = []
      if !call.star {
        for arg in call.args {
          let compiled = compile_expr(ctx, base + subs.len(), arg, scopes, allow_aggregate, false)?
          subs = subs + compiled.subs
          args += [compiled.expr]
        }
      }
      let rebuilt = ast.Function(ast.FunctionCall(name: call.name, distinct: false, star: false, args: args, order_by: [], filter: null, over: null))
      Ok(RewrittenExpr(expr: rebuilt, subs: subs))
    },
    function_dispatch.CallWindow => {
      let _ = window_support.call_kind(call)?
      for arg in call.args {
        let _ = compile_expr(ctx, base, arg, scopes, false, false)?
      }
      Err(failure.DbError.Sql(message: f"misuse of window function {call.name}()"))
    },
    function_dispatch.CallWrongArgs => Err(failure.DbError.Sql(message: f"wrong number of arguments to function {call.name}()")),
    function_dispatch.CallUnknown => {
      for arg in call.args {
        let _ = compile_expr(ctx, base, arg, scopes, allow_aggregate, false)?
      }
      Err(failure.DbError.Sql(message: "no such function: " + call.name))
    },
    function_dispatch.CallAggregate => {
      if !allow_aggregate {
        for arg in call.args {
          let _ = compile_expr(ctx, base, arg, scopes, false, false)?
        }
        return Err(failure.DbError.Sql(message: f"misuse of aggregate function {call.name}()"))
      }
      var subs: List[SubqueryEntry] = []
      var args: List[ast.Expr] = []
      for arg in call.args {
        let compiled = compile_expr(ctx, base + subs.len(), arg, scopes, false, false)?
        subs = subs + compiled.subs
        args += [compiled.expr]
      }
      var order_by: List[ast.OrderTerm] = []
      for term in call.order_by {
        let compiled = compile_expr(ctx, base + subs.len(), term.expr, scopes, false, false)?
        subs = subs + compiled.subs
        order_by += [ast.OrderTerm(expr: compiled.expr, descending: term.descending, nulls_first: term.nulls_first)]
      }
      var filter_expr: ast.Expr? = null
      if call.filter != null {
        let compiled = compile_expr(ctx, base + subs.len(), call.filter ?? ast.Literal(value.SqlNull), scopes, false, false)?
        subs = subs + compiled.subs
        filter_expr = compiled.expr
      }
      if call.distinct and call.args.len() != 1 {
        return Err(failure.DbError.Sql(message: "DISTINCT aggregates must have exactly one argument"))
      }
      let rebuilt = ast.Function(ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args, order_by: order_by, filter: filter_expr, over: call.over))
      Ok(RewrittenExpr(expr: rebuilt, subs: subs))
    },
    function_dispatch.CallScalar => {
      var subs: List[SubqueryEntry] = []
      var args: List[ast.Expr] = []
      for arg in call.args {
        let compiled = compile_expr(ctx, base + subs.len(), arg, scopes, allow_aggregate, false)?
        subs = subs + compiled.subs
        args += [compiled.expr]
      }
      if call.filter != null {
        return Err(failure.DbError.Sql(message: f"FILTER may not be used with non-aggregate {call.name}()"))
      }
      if call.order_by.len() > 0 {
        return Err(failure.DbError.Sql(message: f"ORDER BY may not be used with non-aggregate {call.name}()"))
      }
      let rebuilt = ast.Function(ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args, order_by: [], filter: null, over: call.over))
      Ok(RewrittenExpr(expr: rebuilt, subs: subs))
    },
  }
}

pure expr_affinity(expr: ast.Expr, scopes: List[relation.Scope]) -> Result[value.Affinity, failure.DbError] {
  match expr {
    ast.Column(reference) => {
      match resolve_column_ref(reference, scopes)? {
        ColumnFound(depth, position, is_rowid) => {
          if is_rowid { return Ok(value.IntegerAffinity) }
          Ok(scopes[depth].columns[position].affinity)
        },
        ColumnString => Ok(value.NoAffinity),
        ColumnMissing => Ok(value.NoAffinity),
      }
    },
    ast.Collate(inner, _) => expr_affinity(inner, scopes),
    ast.Cast(_, declared) => Ok(affinity.affinity_from_declared_type(bytes.from_text(declared))),
    ast.Function(_) => {
      let marker = subquery.scalar_marker(expr)
      if marker != null {
        return Ok((marker ?? subquery.ScalarMarker(index: 0, affinity: value.NoAffinity, width: 1)).affinity)
      }
      Ok(value.NoAffinity)
    },
    else => Ok(value.NoAffinity),
  }
}

pure no_coll_info() -> CollInfo {
  CollInfo(kind: value.Binary, explicit: false, has: false)
}

pure syntactic_explicit(expr: ast.Expr) -> Str? {
  subquery.syntactic_collation(expr)
}

pure explicit_only_info(expr: ast.Expr) -> Result[CollInfo, failure.DbError] {
  let name = syntactic_explicit(expr)
  if name == null { return Ok(no_coll_info()) }
  let kind = parse_collation(name ?? "")?
  Ok(CollInfo(kind: kind, explicit: true, has: true))
}

pure expr_collation_info(expr: ast.Expr, scopes: List[relation.Scope]) -> Result[CollInfo, failure.DbError] {
  match expr {
    ast.Column(reference) => {
      match resolve_column_ref(reference, scopes)? {
        ColumnFound(depth, position, is_rowid) => {
          if is_rowid { return Ok(no_coll_info()) }
          let column = scopes[depth].columns[position]
          Ok(CollInfo(kind: column.collation, explicit: false, has: true))
        },
        else => Ok(no_coll_info()),
      }
    },
    ast.Collate(_, name) => {
      let kind = parse_collation(name)?
      Ok(CollInfo(kind: kind, explicit: true, has: true))
    },
    ast.Cast(inner, _) => expr_collation_info(inner, scopes),
    ast.Unary(op, inner) => {
      let info = expr_collation_info(inner, scopes)?
      match op {
        ast.Identity => Ok(info),
        else => {
          if info.explicit {
            Ok(CollInfo(kind: info.kind, explicit: true, has: true))
          } else {
            Ok(no_coll_info())
          }
        }
      }
    },
    ast.Binary(_, left, right) => {
      let left_info = expr_collation_info(left, scopes)?
      if left_info.explicit { return Ok(CollInfo(kind: left_info.kind, explicit: true, has: true)) }
      let right_info = expr_collation_info(right, scopes)?
      if right_info.explicit { return Ok(CollInfo(kind: right_info.kind, explicit: true, has: true)) }
      Ok(no_coll_info())
    },
    ast.Pattern(_) => explicit_only_info(expr),
    ast.Between(_) => explicit_only_info(expr),
    ast.In(_) => explicit_only_info(expr),
    ast.Case(_) => explicit_only_info(expr),
    ast.Function(_) => explicit_only_info(expr),
    else => Ok(no_coll_info()),
  }
}

pure result_collation(expr: ast.Expr, scopes: List[relation.Scope]) -> Result[value.Collation, failure.DbError] {
  let info = expr_collation_info(expr, scopes)?
  if info.has { Ok(info.kind) } else { Ok(value.Binary) }
}

pure default_output_name(expr: ast.Expr, source_scope: relation.Scope, display_names: List[Str], source_text: Str) -> Result[Str, failure.DbError] {
  match expr {
    ast.Column(reference) => {
      match resolve_column_ref(reference, [source_scope])? {
        ColumnFound(_, position, _is_rowid) => Ok(if position < display_names.len() { display_names[position] } else { source_scope.columns[position].name }),
        ColumnString => Ok("\"" + reference.name.replace("\"", with: "\"\"") + "\""),
        ColumnMissing => Ok(source_text),
      }
    },
    else => Ok(source_text),
  }
}

pure contains_str(items: List[Str], target: Str) -> Bool {
  for item in items {
    if item == target { return true }
  }
  false
}


pure has_binding(bindings: List[AliasBinding], name: Str) -> Bool {
  for binding in bindings {
    if ident_eq(binding.name, name) { return true }
  }
  false
}


proc compile_star_entries(source: CompiledSource, entries: List[join_layout.StarEntry]) -> Result[StarPart, failure.DbError] {
  let _ = join_layout.check_star_entries(entries)?
  var columns: List[ColumnMeta] = []
  var items: List[OutputItem] = []
  for entry in entries {
    if entry.needs_unique and count_visible_scope_name(source.scope, entry.name) > 1 {
      return Err(failure.DbError.Sql(message: "ambiguous column name: " + entry.name))
    }
    columns += [ColumnMeta(name: entry.name, affinity: entry.affinity, collation: entry.collation)]
    items += [OutputItem(source: OutputColumn(entry.value_index))]
  }
  Ok(StarPart(columns: columns, items: items))
}

proc star_source_entries(source: CompiledSource, qualifier: Str) -> Result[List[join_layout.StarEntry], failure.DbError] {
  var entries: List[join_layout.StarEntry] = []
  var matched = false
  for item in source.star_sources {
    if ident_eq(item.source, qualifier) {
      matched = true
      entries = entries + item.entries
    }
  }
  if !matched {
    return Err(failure.DbError.Sql(message: "no such table: " + qualifier))
  }
  Ok(entries)
}

proc add_named_outputs(named: List[AliasBinding], columns: List[ColumnMeta], base_index: Int) -> List[AliasBinding] {
  var out = named
  var index = 0
  while index < columns.len() {
    let column = columns[index]
    if !has_binding(out, column.name) {
      out += [AliasBinding(name: column.name, output_index: base_index + index, affinity: column.affinity, collation: column.collation, raw: null)]
    }
    index += 1
  }
  out
}

proc compile_output(ctx: CompileContext, base_in: Int, source: CompiledSource, output_columns: List[ast.OutputColumn]) -> Result[CompiledOutput, failure.DbError] {
  var metas: List[ColumnMeta] = []
  var has_collation: List[Bool] = []
  var items: List[OutputItem] = []
  var aliases: List[AliasBinding] = []
  var named_outputs: List[AliasBinding] = []
  var subs: List[SubqueryEntry] = []
  var base = base_in
  for output_column in output_columns {
    match output_column {
      ast.AllColumns => {
        match source.base {
          BaseNone => { return Err(failure.DbError.Sql(message: "no tables specified")) },
          else => {},
        }
        let part = compile_star_entries(source, source.star_all)?
        let base_index = metas.len()
        named_outputs = add_named_outputs(named_outputs, part.columns, base_index)
        for _column in part.columns { has_collation += [true] }
        metas = metas + part.columns
        items = items + part.items
      },
      ast.TableColumns(qualifier) => {
        let entries = star_source_entries(source, qualifier)?
        let part = compile_star_entries(source, entries)?
        let base_index = metas.len()
        named_outputs = add_named_outputs(named_outputs, part.columns, base_index)
        for _column in part.columns { has_collation += [true] }
        metas = metas + part.columns
        items = items + part.items
      },
      ast.Output(out) => {
        let scopes: List[relation.Scope] = [source.scope]
        let compiled = compile_expr(ctx, base, out.expr, scopes, true, false)?
        base += compiled.subs.len()
        subs = subs + compiled.subs
        let name = if out.alias != null {
          out.alias ?? out.source_text
        } else {
          default_output_name(out.expr, source.scope, source.display_names, out.source_text)?
        }
        let full = scopes + ctx.outer_scopes
        let column_affinity = expr_affinity(compiled.expr, full)?
        let info = expr_collation_info(compiled.expr, full)?
        let column_collation = if info.has { info.kind } else { value.Binary }
        let output_index = metas.len()
        metas += [ColumnMeta(name: name, affinity: column_affinity, collation: column_collation)]
        has_collation += [info.has]
        items += [OutputItem(source: OutputCompute(compiled.expr))]
        if out.alias != null {
          let alias_name = out.alias ?? ""
          if !has_binding(aliases, alias_name) {
            aliases += [AliasBinding(name: alias_name, output_index: output_index, affinity: column_affinity, collation: column_collation, raw: out.expr)]
          }
          if !has_binding(named_outputs, alias_name) {
            named_outputs += [AliasBinding(name: alias_name, output_index: output_index, affinity: column_affinity, collation: column_collation, raw: out.expr)]
          }
        }
      },
    }
  }
  if metas.len() > ctx.limits.columns {
    return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many columns"))
  }
  Ok(CompiledOutput(columns: metas, has_collation: has_collation, items: items, aliases: aliases, named_outputs: named_outputs, subs: subs))
}

pure peel_collates(expr: ast.Expr) -> PeeledOrdinal {
  match expr {
    ast.Collate(inner, name) => {
      let inner_peeled = peel_collates(inner)
      PeeledOrdinal(core: inner_peeled.core, has_collate: true, collation: name)
    },
    else => PeeledOrdinal(core: expr, has_collate: false, collation: null),
  }
}

pure ordinal_value(core: ast.Expr) -> Int? {
  match core {
    ast.Literal(value.SqlInt(integer)) => {
      if integer < -2147483648 or integer > 2147483647 { return null }
      let out: Int? = integer
      out
    },
    ast.Unary(ast.Negate, inner) => match inner {
      ast.Literal(value.SqlInt(integer)) => {
        if integer < -2147483648 or integer > 2147483647 { return null }
        if integer == -9223372036854775807 - 1 { return null }
        let out: Int? = -integer
        out
      },
      else => null,
    },
    ast.Unary(ast.Identity, inner) => ordinal_value(inner),
    else => null,
  }
}

pure ordinal_suffix(position: Int) -> Str {
  let rest = position % 100
  if rest >= 11 and rest <= 13 { return "th" }
  let last = position % 10
  if last == 1 { return "st" }
  if last == 2 { return "nd" }
  if last == 3 { return "rd" }
  "th"
}

pure simple_output_name(core: ast.Expr) -> Str? {
  match core {
    ast.Column(reference) => {
      if reference.table != null or reference.schema != null { return null }
      let out: Str? = reference.name
      out
    },
    else => null,
  }
}

pure find_named_output(named: List[AliasBinding], name: Str) -> AliasBinding? {
  for binding in named {
    if ident_eq(binding.name, name) {
      let out: AliasBinding? = binding
      return out
    }
  }
  null
}

pure alias_value_expr(binding: AliasBinding, items: List[OutputItem], source_scope: relation.Scope) -> ast.Expr {
  match items[binding.output_index].source {
    OutputCompute(expr) => expr,
    OutputColumn(index) => ast.Column(ast.ColumnRef(schema: null, table: source_scope.columns[index].source, name: source_scope.columns[index].name, double_quoted: false)),
    OutputGroupKey(_) => ast.Literal(value.SqlNull),
  }
}

pure substitute_expr_option(expr: ast.Expr?, source_scope: relation.Scope, aliases: List[AliasBinding], items: List[OutputItem]) -> Result[ast.Expr?, failure.DbError] {
  if expr == null { return Ok(null) }
  let substituted = substitute_aliases_expr(expr ?? ast.Literal(value.SqlNull), source_scope, aliases, items)?
  let out: ast.Expr? = substituted
  Ok(out)
}

pure substitute_order_term(term: ast.OrderTerm, source_scope: relation.Scope, aliases: List[AliasBinding], items: List[OutputItem]) -> Result[ast.OrderTerm, failure.DbError] {
  let substituted = substitute_aliases_expr(term.expr, source_scope, aliases, items)?
  Ok(ast.OrderTerm(expr: substituted, descending: term.descending, nulls_first: term.nulls_first))
}

pure substitute_function_call(call: ast.FunctionCall, source_scope: relation.Scope, aliases: List[AliasBinding], items: List[OutputItem]) -> Result[ast.FunctionCall, failure.DbError] {
  var args: List[ast.Expr] = []
  for arg in call.args { args += [substitute_aliases_expr(arg, source_scope, aliases, items)?] }
  var order_by: List[ast.OrderTerm] = []
  for term in call.order_by { order_by += [substitute_order_term(term, source_scope, aliases, items)?] }
  let filter = substitute_expr_option(call.filter, source_scope, aliases, items)?
  Ok(ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args, order_by: order_by, filter: filter, over: call.over))
}

pure substitute_aliases_maybe(expr: ast.Expr, source_scope: relation.Scope, aliases: List[AliasBinding], items: List[OutputItem]) -> Result[ast.Expr?, failure.DbError] {
  if aliases.len() == 0 { return Ok(null) }
  match expr {
    ast.Literal(_) => Ok(null),
    ast.Boolean(_) => Ok(null),
    ast.Parameter(_) => Ok(null),
    ast.Column(reference) => {
      if reference.table != null or reference.schema != null { return Ok(null) }
      let binding = find_named_output(aliases, reference.name)
      if binding == null { return Ok(null) }
      match resolve_column_ref(reference, [source_scope])? {
        ColumnFound(_, _, _) => Ok(null),
        else => {
          let chosen = binding ?? AliasBinding(name: "", output_index: 0, affinity: value.NoAffinity, collation: value.Binary, raw: null)
          let out: ast.Expr? = alias_value_expr(chosen, items, source_scope)
          Ok(out)
        },
      }
    },
    ast.Unary(op, inner) => {
      let sub_opt = substitute_aliases_maybe(inner, source_scope, aliases, items)?
      if sub_opt == null { return Ok(null) }
      let out: ast.Expr? = ast.Unary(op, sub_opt ?? inner)
      Ok(out)
    },
    ast.Binary(op, left, right) => {
      let left_new = substitute_aliases_maybe(left, source_scope, aliases, items)?
      let right_new = substitute_aliases_maybe(right, source_scope, aliases, items)?
      if left_new == null and right_new == null { return Ok(null) }
      let out: ast.Expr? = ast.Binary(op, left_new ?? left, right_new ?? right)
      Ok(out)
    },
    ast.Pattern(test) => {
      let subject = substitute_aliases_maybe(test.subject, source_scope, aliases, items)?
      let pattern = substitute_aliases_maybe(test.pattern, source_scope, aliases, items)?
      let escape = substitute_expr_option(test.escape, source_scope, aliases, items)?
      if subject == null and pattern == null and escape == null { return Ok(null) }
      let out: ast.Expr? = ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: subject ?? test.subject, pattern: pattern ?? test.pattern, escape: escape))
      Ok(out)
    },
    ast.Between(range) => {
      let subject = substitute_aliases_maybe(range.subject, source_scope, aliases, items)?
      let low = substitute_aliases_maybe(range.low, source_scope, aliases, items)?
      let high = substitute_aliases_maybe(range.high, source_scope, aliases, items)?
      if subject == null and low == null and high == null { return Ok(null) }
      let out: ast.Expr? = ast.Between(ast.RangeTest(negated: range.negated, subject: subject ?? range.subject, low: low ?? range.low, high: high ?? range.high))
      Ok(out)
    },
    ast.In(test) => {
      let subject = substitute_aliases_maybe(test.subject, source_scope, aliases, items)?
      match test.source {
        ast.InList(list) => {
          var changed = subject != null
          var items_out: List[ast.Expr] = []
          for item in list {
            let maybe = substitute_aliases_maybe(item, source_scope, aliases, items)?
            if maybe != null { changed = true }
            items_out += [maybe ?? item]
          }
          if !changed { return Ok(null) }
          let subj = subject ?? test.subject
          let updated = ast.In(ast.InTest(negated: test.negated, subject: subj, source: ast.InList(items_out)))
          let out: ast.Expr? = updated
          Ok(out)
        },
        ast.InSelect(select) => {
          if subject == null { return Ok(null) }
          let updated = ast.In(ast.InTest(negated: test.negated, subject: subject ?? test.subject, source: ast.InSelect(select)))
          let out: ast.Expr? = updated
          Ok(out)
        },
        ast.InTable(table) => {
          if subject == null { return Ok(null) }
          let updated = ast.In(ast.InTest(negated: test.negated, subject: subject ?? test.subject, source: ast.InTable(table)))
          let out: ast.Expr? = updated
          Ok(out)
        },
      }
    },
    ast.Collate(inner, name) => {
      let sub_opt = substitute_aliases_maybe(inner, source_scope, aliases, items)?
      if sub_opt == null { return Ok(null) }
      let out: ast.Expr? = ast.Collate(sub_opt ?? inner, name)
      Ok(out)
    },
    ast.Cast(inner, name) => {
      let sub_opt = substitute_aliases_maybe(inner, source_scope, aliases, items)?
      if sub_opt == null { return Ok(null) }
      let out: ast.Expr? = ast.Cast(sub_opt ?? inner, name)
      Ok(out)
    },
    ast.Case(node) => {
      let subject = substitute_expr_option(node.subject, source_scope, aliases, items)?
      var changed = subject != null
      var arms: List[ast.CaseArm] = []
      for arm in node.arms {
        let condition = substitute_aliases_maybe(arm.condition, source_scope, aliases, items)?
        let result = substitute_aliases_maybe(arm.result, source_scope, aliases, items)?
        if condition != null or result != null { changed = true }
        arms += [ast.CaseArm(condition: condition ?? arm.condition, result: result ?? arm.result)]
      }
      let otherwise = substitute_expr_option(node.otherwise, source_scope, aliases, items)?
      if otherwise != null { changed = true }
      if !changed { return Ok(null) }
      let updated = ast.Case(ast.CaseExpr(subject: subject, arms: arms, otherwise: otherwise))
      let out: ast.Expr? = updated
      Ok(out)
    },
    ast.Function(call) => {
      var changed = false
      var args: List[ast.Expr] = []
      for arg in call.args {
        let maybe = substitute_aliases_maybe(arg, source_scope, aliases, items)?
        if maybe != null { changed = true }
        args += [maybe ?? arg]
      }
      var order_by: List[ast.OrderTerm] = []
      for term in call.order_by {
        let maybe = substitute_aliases_maybe(term.expr, source_scope, aliases, items)?
        if maybe != null { changed = true }
        order_by += [ast.OrderTerm(expr: maybe ?? term.expr, descending: term.descending, nulls_first: term.nulls_first)]
      }
      let filter = substitute_expr_option(call.filter, source_scope, aliases, items)?
      if filter != null { changed = true }
      if !changed { return Ok(null) }
      let updated = ast.Function(ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args, order_by: order_by, filter: filter, over: call.over))
      let out: ast.Expr? = updated
      Ok(out)
    },
    ast.Exists(select) => Ok(null),
    ast.Scalar(select) => Ok(null),
    ast.RowValue(list) => {
      var changed = false
      var items_out: List[ast.Expr] = []
      for item in list {
        let maybe = substitute_aliases_maybe(item, source_scope, aliases, items)?
        if maybe != null { changed = true }
        items_out += [maybe ?? item]
      }
      if !changed { return Ok(null) }
      let out: ast.Expr? = ast.RowValue(items_out)
      Ok(out)
    },
    ast.Raise(action, payload) => {
      let new_payload = substitute_expr_option(payload, source_scope, aliases, items)?
      if new_payload == null { return Ok(null) }
      let out: ast.Expr? = ast.Raise(action, new_payload)
      Ok(out)
    },
  }
}

pure substitute_aliases_expr(expr: ast.Expr, source_scope: relation.Scope, aliases: List[AliasBinding], items: List[OutputItem]) -> Result[ast.Expr, failure.DbError] {
  let maybe = substitute_aliases_maybe(expr, source_scope, aliases, items)?
  let out = maybe ?? expr
  Ok(out)
}

proc compile_order(ctx: CompileContext, base_in: Int, terms: List[ast.OrderTerm], source_scope: relation.Scope, columns: List[ColumnMeta], aliases: List[AliasBinding], named_outputs: List[AliasBinding], items: List[OutputItem]) -> Result[OrderCompiled, failure.DbError] {
  var keys: List[OrderKeyPlan] = []
  var sort_keys: List[sort.SortKey] = []
  var subs: List[SubqueryEntry] = []
  var base = base_in
  var term_index = 0
  for term in terms {
    let direction = if term.descending { sort.Descending } else { sort.Ascending }
    let nulls = if term.nulls_first != null {
      if term.nulls_first ?? false { sort.NullsFirst } else { sort.NullsLast }
    } else {
      sort.default_nulls(direction)
    }
    let peeled = peel_collates(term.expr)
    let ordinal = ordinal_value(peeled.core)
    var key_plan = OrderKeyPlan(source: OrderOutput(0), collation: value.Binary, direction: direction, nulls: nulls)
    if ordinal != null {
      let number = ordinal ?? 0
      if number < 1 or number > columns.len() {
        let position = term_index + 1
        let suffix = ordinal_suffix(position)
        let message = f"{position}{suffix} ORDER BY term out of range - should be between 1 and {columns.len()}"
        return Err(failure.DbError.Sql(message: message))
      }
      let coll = if peeled.has_collate {
        parse_collation(peeled.collation ?? "")?
      } else {
        columns[number - 1].collation
      }
      key_plan = OrderKeyPlan(source: OrderOutput(number - 1), collation: coll, direction: direction, nulls: nulls)
    } else {
      let simple_name = simple_output_name(peeled.core)
      var named: AliasBinding? = null
      if simple_name != null {
        named = find_named_output(named_outputs, simple_name ?? "")
      }
      if named != null {
        let binding = named ?? AliasBinding(name: "", output_index: 0, affinity: value.NoAffinity, collation: value.Binary, raw: null)
        let coll = if peeled.has_collate {
          parse_collation(peeled.collation ?? "")?
        } else {
          binding.collation
        }
        key_plan = OrderKeyPlan(source: OrderOutput(binding.output_index), collation: coll, direction: direction, nulls: nulls)
      } else {
        let substituted = substitute_aliases_expr(term.expr, source_scope, aliases, items)?
        let compiled = compile_expr(ctx, base, substituted, [source_scope], true, false)?
        base += compiled.subs.len()
        subs = subs + compiled.subs
        let full = [source_scope] + ctx.outer_scopes
        let info = expr_collation_info(compiled.expr, full)?
        let coll = if info.has { info.kind } else { value.Binary }
        key_plan = OrderKeyPlan(source: OrderExpression(compiled.expr), collation: coll, direction: direction, nulls: nulls)
      }
    }
    keys += [key_plan]
    sort_keys += [sort.SortKey(column: columns.len() + term_index, collation: key_plan.collation, direction: direction, nulls: nulls)]
    term_index += 1
  }
  Ok(OrderCompiled(keys: keys, sort_keys: sort_keys, subs: subs))
}

pure float_exact_integer(real_value: Float) -> Int? {
  if number.real_is_nan(real_value) { return null }
  if real_value < -9223372036854775808.0 or real_value >= 9223372036854775808.0 { return null }
  match real_value.floor() {
    Ok(floored) => {
      if real_value == floored.float() {
        let out: Int? = floored
        out
      } else {
        null
      }
    },
    Err(_) => null,
  }
}

pure limit_integer(item: value.Value) -> Result[Int, failure.DbError] {
  match item {
    value.SqlInt(integer) => Ok(integer),
    value.SqlReal(real_value) => {
      let exact = float_exact_integer(real_value)
      if exact == null { return Err(failure.DbError.Mismatch(message: "datatype mismatch")) }
      Ok(exact ?? 0)
    },
    value.SqlText(data) => {
      let integer_scan = number.parse_integer_text(data)
      if integer_scan.code == 0 { return Ok(integer_scan.value) }
      let real_scan = number.parse_real_text(data)
      if real_scan.code > 0 {
        let exact = float_exact_integer(real_scan.value)
        if exact != null { return Ok(exact ?? 0) }
      }
      Err(failure.DbError.Mismatch(message: "datatype mismatch"))
    },
    else => Err(failure.DbError.Mismatch(message: "datatype mismatch")),
  }
}

proc dispatch_function(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[relation.Operand?, failure.DbError] {
  function_dispatch.call(name, args, facts)
}

proc no_subquery(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported"))
}

proc compile_limits(ctx: CompileContext, select: ast.Select) -> Result[LimitsCompiled, failure.DbError] {
  if ctx.probe { return Ok(LimitsCompiled(limit: -1, offset: 0)) }
  var limit_value = -1
  var offset_value = 0
  if select.limit != null {
    let limit_expr = select.limit ?? ast.Literal(value.SqlNull)
    let compiled = compile_expr(ctx, 0, limit_expr, [empty_scope()], false, false)?
    let limit_raw = evaluate_compiled_constant(ctx, compiled.expr, compiled.subs)?
    let limit_number = limit_integer(limit_raw)?
    if limit_number >= 0 { limit_value = limit_number } else { limit_value = -1 }
  }
  if select.offset != null {
    let offset_expr = select.offset ?? ast.Literal(value.SqlNull)
    let compiled = compile_expr(ctx, 0, offset_expr, [empty_scope()], false, false)?
    let offset_raw = evaluate_compiled_constant(ctx, compiled.expr, compiled.subs)?
    let offset_number = limit_integer(offset_raw)?
    if offset_number > 0 { offset_value = offset_number } else { offset_value = 0 }
  }
  Ok(LimitsCompiled(limit: limit_value, offset: offset_value))
}

pure sort_cap(limits: LimitsCompiled) -> Int {
  if limits.limit < 0 {
    -1
  } else if limits.offset > 9223372036854775807 - limits.limit {
    9223372036854775807
  } else {
    limits.offset + limits.limit
  }
}

proc compile_values(ctx: CompileContext, select: ast.Select, rows: List[List[ast.Expr]]) -> Result[QueryPlan, failure.DbError] {
  if rows.len() == 0 {
    return Err(failure.DbError.Sql(message: "all VALUES must have the same number of terms"))
  }
  let width = rows[0].len()
  for row in rows {
    if row.len() != width {
      return Err(failure.DbError.Sql(message: "all VALUES must have the same number of terms"))
    }
  }
  if width > ctx.limits.columns {
    return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many columns"))
  }
  let scopes: List[relation.Scope] = [empty_scope()]
  var subs: List[SubqueryEntry] = []
  var compiled_rows: List[List[ast.Expr]] = []
  for row in rows {
    var compiled_row: List[ast.Expr] = []
    for expr in row {
      let compiled = compile_expr(ctx, subs.len(), expr, scopes, false, false)?
      subs = subs + compiled.subs
      compiled_row += [compiled.expr]
    }
    compiled_rows += [compiled_row]
  }
  var columns: List[ColumnMeta] = []
  var has_collation: List[Bool] = []
  let full_scopes: List[relation.Scope] = [empty_scope()] + ctx.outer_scopes
  var index = 0
  while index < width {
    let position = index + 1
    var info = no_coll_info()
    if compiled_rows.len() > 0 and index < compiled_rows[0].len() {
      info = expr_collation_info(compiled_rows[0][index], full_scopes)?
    }
    let coll = if info.has { info.kind } else { value.Binary }
    columns += [ColumnMeta(name: f"column{position}", affinity: value.NoAffinity, collation: coll)]
    has_collation += [info.has]
    index += 1
  }
  let result_exprs: List[ast.Expr] = if compiled_rows.len() > 0 { compiled_rows[0] } else { [] }
  Ok(QueryPlan(
    columns: columns,
    output: [],
    source: PlanNone,
    source_scope: empty_scope(),
    source_env: make_env_split(empty_scope()),
    values_rows: compiled_rows,
    filter: null,
    having: null,
    group: null,
    parameter_base: 0,
    window_base: 0,
    windows: [],
    distinct: false,
    order_keys: [],
    sort_keys: [],
    sort_limit: -1,
    limit: -1,
    offset: 0,
    parameters: ctx.parameters,
    facts: ctx.facts,
    limits: ctx.limits,
    max_payload: ctx.max_payload,
    snapshot: ctx.snapshot,
    temp_snapshot: ctx.temp.snapshot,
    subqueries: subs,
    result_exprs: result_exprs,
    result_has_collation: has_collation,
    compound_members: null,
    fts: null,
    dropped_order: false,
  ))
}

pure table_scope(table: schema.Table, source_name: Str) -> relation.Scope {
  var columns: List[relation.ScopeColumn] = []
  for column in table.columns {
    columns += [relation.ScopeColumn(source: source_name, name: column.definition.name, affinity: column.affinity, collation: column.collation, hidden: column.hidden, rowid: false)]
  }
  if !table.body.without_rowid {
    var rowid_name = "rowid"
    if table.rowid_alias != null {
      rowid_name = table.columns[table.rowid_alias ?? 0].definition.name
    }
    columns += [relation.ScopeColumn(source: source_name, name: rowid_name, affinity: value.IntegerAffinity, collation: value.Binary, hidden: false, rowid: true)]
  }
  relation.Scope(columns: columns)
}

pure system_scope(source_name: Str) -> relation.Scope {
  var columns: List[relation.ScopeColumn] = [
    relation.ScopeColumn(source: source_name, name: "type", affinity: value.TextAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: source_name, name: "name", affinity: value.TextAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: source_name, name: "tbl_name", affinity: value.TextAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: source_name, name: "rootpage", affinity: value.IntegerAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: source_name, name: "sql", affinity: value.TextAffinity, collation: value.Binary, hidden: false, rowid: false),
  ]
  columns += [relation.ScopeColumn(source: source_name, name: "rowid", affinity: value.IntegerAffinity, collation: value.Binary, hidden: false, rowid: true)]
  relation.Scope(columns: columns)
}

pure disambiguate_names(names: List[Str]) -> List[Str] {
  var used: List[Str] = []
  var out: List[Str] = []
  for name in names {
    var candidate = name
    if contains_str_ci(used, candidate) {
      var suffix = 1
      var chosen = false
      while !chosen {
        let next_name = name + ":" + f"{suffix}"
        if !contains_str_ci(used, next_name) {
          candidate = next_name
          chosen = true
        }
        suffix += 1
      }
    }
    used += [candidate]
    out += [candidate]
  }
  out
}

pure contains_str_ci(items: List[Str], target: Str) -> Bool {
  for item in items {
    if ident_eq(item, target) { return true }
  }
  false
}

proc check_table_hint(hint: ast.IndexHint, table: schema.Table) -> Result[Unit, failure.DbError] {
  match hint {
    ast.AnyIndex => Ok(()),
    ast.NotIndexed => Ok(()),
    ast.IndexedBy(name) => {
      let key = ascii_fold(name)
      for index in table.indexes {
        if ascii_fold(index.name) == key { return Ok(()) }
      }
      Err(failure.DbError.Sql(message: "no such index: " + name))
    },
  }
}

proc check_view_hint(hint: ast.IndexHint) -> Result[Unit, failure.DbError] {
  match hint {
    ast.IndexedBy(name) => Err(failure.DbError.Sql(message: "no such index: " + name)),
    else => Ok(()),
  }
}

proc compile_view_source(ctx: CompileContext, view: schema.View, alias: Str?, temporary: Bool) -> Result[CompiledSource, failure.DbError] {
  let key = if temporary { "temp:" + ascii_fold(view.name) } else { "main:" + ascii_fold(view.name) }
  if contains_str(ctx.view_stack, key) {
    return Err(failure.DbError.Sql(message: "view " + view.name + " is circularly defined"))
  }
  if ctx.view_stack.len() >= ctx.limits.expression_depth {
    return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "view nesting exceeds the expression depth limit"))
  }
  let child_temp = if temporary { ctx.temp } else { empty_temp_scope() }
  let child_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: [], depth: ctx.depth, probe: ctx.probe, view_stack: ctx.view_stack + [key], aliases: [], ctes: cte.CteScopeMissing, cte_stack: [], recursive_binding: null, temp: child_temp)
  let inner = compile_select_with(child_ctx, view.definition.select)?
  var base_names: List[Str] = []
  if view.definition.columns.len() > 0 {
    if view.definition.columns.len() != inner.columns.len() {
      let expected = view.definition.columns.len()
      let actual = inner.columns.len()
      return Err(failure.DbError.Sql(message: f"expected {expected} columns for '{view.name}' but got {actual}"))
    }
    base_names = view.definition.columns
  } else {
    for column in inner.columns {
      base_names += [column.name]
    }
  }
  let names = disambiguate_names(base_names)
  var columns: List[ColumnMeta] = []
  var source_name = view.name
  if alias != null { source_name = alias ?? view.name }
  var scope_columns: List[relation.ScopeColumn] = []
  var index = 0
  while index < inner.columns.len() {
    let meta = inner.columns[index]
    let name = names[index]
    columns += [ColumnMeta(name: name, affinity: meta.affinity, collation: meta.collation)]
    scope_columns += [relation.ScopeColumn(source: source_name, name: name, affinity: meta.affinity, collation: meta.collation, hidden: false, rowid: false)]
    index += 1
  }
  let scope = relation.Scope(columns: scope_columns)
  let entries = scope_star_entries(scope, source_name)
  let compiled = CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseView(BaseViewData(inner: inner)), star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)], subs: [])
  Ok(compiled)
}

pure cte_source_scope(columns: List[ColumnMeta], source_name: Str) -> relation.Scope {
  var scope_columns: List[relation.ScopeColumn] = []
  for column in columns {
    scope_columns += [relation.ScopeColumn(source: source_name, name: column.name, affinity: column.affinity, collation: column.collation, hidden: false, rowid: false)]
  }
  relation.Scope(columns: scope_columns)
}

pure cte_result_names(cte_name: Str, declared: List[Str], actual: List[Str]) -> Result[List[Str], failure.DbError] {
  if declared.len() == 0 { return Ok(disambiguate_names(actual)) }
  if declared.len() != actual.len() {
    return Err(failure.DbError.Sql(message: f"table {cte_name} has {actual.len()} values for {declared.len()} columns"))
  }
  Ok(disambiguate_names(declared))
}

pure named_columns(metas: List[ColumnMeta], names: List[Str]) -> List[ColumnMeta] {
  var out: List[ColumnMeta] = []
  var index = 0
  while index < metas.len() and index < names.len() {
    let meta = metas[index]
    out += [ColumnMeta(name: names[index], affinity: meta.affinity, collation: meta.collation)]
    index += 1
  }
  out
}

pure cte_compiled_source(columns: List[ColumnMeta], source_name: Str, base: SourceBase) -> CompiledSource {
  let scope = cte_source_scope(columns, source_name)
  let entries = scope_star_entries(scope, source_name)
  CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: base, star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)], subs: [])
}

proc compile_working_source(ts: ast.TableSource, binding: RecursiveBinding) -> Result[CompiledSource, failure.DbError] {
  check_view_hint(ts.hint)?
  let source_name = if ts.alias != null { ts.alias ?? binding.name } else { binding.name }
  Ok(cte_compiled_source(binding.columns, source_name, BaseWorking))
}

proc compile_recursive_cte_source(ctx: CompileContext, matched: cte.CteMatch, body_select: ast.Select, shape: cte.RecursiveShape, source_name: Str, body_ctx: CompileContext) -> Result[CompiledSource, failure.DbError] {
  let spec = matched.cte
  var initial_plans: List[QueryPlan] = []
  for term in shape.initial {
    initial_plans += [compile_compound_term(body_ctx, term)?]
  }
  if initial_plans.len() == 0 {
    return Err(failure.DbError.Sql(message: "circular reference: " + spec.name))
  }
  let first = initial_plans[0]
  var actual_names: List[Str] = []
  for column in first.columns {
    actual_names += [column.name]
  }
  let finals = cte_result_names(spec.name, spec.columns, actual_names)?
  let columns = named_columns(first.columns, finals)
  let binding = RecursiveBinding(name: spec.name, columns: columns)
  let recursive_ctx = CompileContext(schema: body_ctx.schema, snapshot: body_ctx.snapshot, parameters: body_ctx.parameters, facts: body_ctx.facts, limits: body_ctx.limits, max_payload: body_ctx.max_payload, outer_scopes: body_ctx.outer_scopes, depth: body_ctx.depth, probe: body_ctx.probe, view_stack: body_ctx.view_stack, aliases: [], ctes: body_ctx.ctes, cte_stack: body_ctx.cte_stack, recursive_binding: binding, temp: body_ctx.temp)
  var recursive_plans: List[QueryPlan] = []
  for term in shape.recursive {
    let plan = compile_compound_term(recursive_ctx, term)?
    if plan.group != null {
      return Err(failure.DbError.Sql(message: "recursive aggregate queries not supported"))
    }
    if plan.windows.len() > 0 {
      return Err(failure.DbError.Sql(message: "cannot use window functions in recursive queries"))
    }
    recursive_plans += [plan]
  }
  let width = first.columns.len()
  let all_plans = initial_plans + recursive_plans
  for plan in all_plans {
    if plan.columns.len() != width {
      let op_name = compound_op_sql(if shape.distinct { ast.UnionDistinct } else { ast.UnionAll })
      return Err(failure.DbError.Sql(message: "SELECTs to the left and right of " + op_name + " do not have the same number of result columns"))
    }
  }
  let limits = compile_limits(body_ctx, body_select)?
  if body_select.order_by.len() > 0 {
    let _ordered = compile_compound_order(body_ctx, all_plans, columns, body_select.order_by)?
  }
  let info = RecursiveCtePlan(columns: columns, initial: initial_plans, recursive: recursive_plans, distinct: shape.distinct, limit: limits.limit, offset: limits.offset)
  Ok(cte_compiled_source(columns, source_name, BaseCteRecursion(info)))
}

proc compile_cte_source(ctx: CompileContext, matched: cte.CteMatch, ts: ast.TableSource) -> Result[CompiledSource, failure.DbError] {
  let spec = matched.cte
  let folded = ascii_fold(spec.name)
  if contains_str(ctx.cte_stack, folded) {
    return Err(failure.DbError.Sql(message: "circular reference: " + spec.name))
  }
  check_view_hint(ts.hint)?
  let body_select = match spec.body {
    ast.CteSelect(inner) => inner,
  }
  let body_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: matched.scope.outer_scopes, depth: matched.scope.depth, probe: ctx.probe, view_stack: ctx.view_stack, aliases: [], ctes: cte.CteScopePresent(matched.scope), cte_stack: ctx.cte_stack + [folded], recursive_binding: null, temp: ctx.temp)
  let shape = cte.analyze_body(spec.name, body_select.body, matched.scope.recursive)?
  let source_name = if ts.alias != null { ts.alias ?? spec.name } else { spec.name }
  match shape.kind {
    cte.ShapeOrdinary => {
      let plan = compile_select_with(body_ctx, body_select)?
      var actual_names: List[Str] = []
      for column in plan.columns {
        actual_names += [column.name]
      }
      let finals = cte_result_names(spec.name, spec.columns, actual_names)?
      let columns = named_columns(plan.columns, finals)
      Ok(cte_compiled_source(columns, source_name, BaseSubquery(plan)))
    },
    cte.ShapeRecursive => compile_recursive_cte_source(ctx, matched, body_select, shape, source_name, body_ctx),
  }
}

proc compile_table_source(ctx: CompileContext, ts: ast.TableSource) -> Result[CompiledSource, failure.DbError] {
  let reference = ts.table
  let schema_name = reference.schema
  let display = if schema_name != null {
    (schema_name ?? "") + "." + reference.name
  } else {
    reference.name
  }
  if schema_name != null {
    let folded_schema = ascii_fold(schema_name ?? "")
    if folded_schema != "main" and folded_schema != "temp" {
      return Err(failure.DbError.Sql(message: "no such table: " + display))
    }
  }
  if schema_name == null {
    let binding = ctx.recursive_binding
    if binding != null {
      if ident_eq(binding.name, reference.name) {
        return compile_working_source(ts, binding)
      }
    }
    let matched = cte.find_cte(ctx.ctes, reference.name)
    if matched != null {
      return compile_cte_source(ctx, matched, ts)
    }
  }
  let schema_main = schema_name == null or ident_eq(schema_name ?? "", "main")
  let schema_temp = schema_name != null and ident_eq(schema_name ?? "", "temp")
  let key = ascii_fold(reference.name)
  var choice = ChoiceNone
  if schema_temp or schema_name == null {
    if key == "sqlite_temp_schema" or key == "sqlite_temp_master" {
      choice = ChoiceSystemTemp
    } else if schema_temp and (key == "sqlite_schema" or key == "sqlite_master") {
      choice = ChoiceSystemTemp
    } else {
      match ctx.temp.views.get(key) {
        Ok(view) => { choice = ChoiceView(view, true) },
        Err(_) => {},
      }
    }
  }
  if schema_main and choice == ChoiceNone {
    match ctx.schema.tables.get(key) {
      Ok(table) => { choice = ChoiceTable(table) },
      Err(_) => {
        match ctx.schema.views.get(key) {
          Ok(view) => { choice = ChoiceView(view, false) },
          Err(_) => {
            if key == "sqlite_schema" or key == "sqlite_master" {
              choice = ChoiceSystem
            } else {
              let loaded = catalog.load_catalog(ctx.snapshot, ctx.limits)?
              match loaded.unsupported.get(key) {
                Ok(object) => {
                  return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
                },
                Err(_) => {}
              }
              match loaded.schema.tables.get(key) {
                Ok(table) => { choice = ChoiceTable(table) },
                Err(_) => {
                  match loaded.schema.views.get(key) {
                    Ok(view) => { choice = ChoiceView(view, false) },
                    Err(_) => {}
                  }
                }
              }
            }
          }
        }
      }
    }
  }
  match choice {
    ChoiceTable(table) => {
      check_table_hint(ts.hint, table)?
      let source_name = if ts.alias != null { ts.alias ?? table.name } else { table.name }
      let scope = table_scope(table, source_name)
      let entries = scope_star_entries(scope, source_name)
      Ok(CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseTable(BaseTableData(table: table)), star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)], subs: []))
    },
    ChoiceView(view, temporary) => {
      check_view_hint(ts.hint)?
      compile_view_source(ctx, view, ts.alias, temporary)
    },
    ChoiceSystem => {
      check_view_hint(ts.hint)?
      let source_name = if ts.alias != null { ts.alias ?? reference.name } else { reference.name }
      let scope = system_scope(source_name)
      let entries = scope_star_entries(scope, source_name)
      Ok(CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseSystem, star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)], subs: []))
    },
    ChoiceSystemTemp => {
      check_view_hint(ts.hint)?
      let source_name = if ts.alias != null { ts.alias ?? reference.name } else { reference.name }
      let scope = system_scope(source_name)
      let entries = scope_star_entries(scope, source_name)
      Ok(CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseSystemTemp, star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)], subs: []))
    },
    ChoiceNone => Err(failure.DbError.Sql(message: "no such table: " + display)),
  }
}

pure column_in_scope(reference: ast.ColumnRef, scope: relation.Scope) -> Bool {
  match resolve_column_ref(reference, [scope]) {
    Ok(found) => match found {
      ColumnFound(_, _, _) => true,
      else => false,
    },
    else => false,
  }
}

pure exprs_use_scope(exprs: List[ast.Expr], scope: relation.Scope) -> Bool {
  for expr in exprs {
    if expr_uses_scope(expr, scope) { return true }
  }
  false
}

pure expr_uses_scope(expr: ast.Expr, scope: relation.Scope) -> Bool {
  match expr {
    ast.Literal(_) => false,
    ast.Boolean(_) => false,
    ast.Parameter(_) => false,
    ast.Column(reference) => column_in_scope(reference, scope),
    ast.Unary(_, inner) => expr_uses_scope(inner, scope),
    ast.Binary(_, left, right) => expr_uses_scope(left, scope) or expr_uses_scope(right, scope),
    ast.Pattern(test) => {
      if expr_uses_scope(test.subject, scope) { return true }
      if expr_uses_scope(test.pattern, scope) { return true }
      if test.escape != null {
        return expr_uses_scope(test.escape ?? ast.Literal(value.SqlNull), scope)
      }
      false
    },
    ast.Between(range) => {
      if expr_uses_scope(range.subject, scope) { return true }
      if expr_uses_scope(range.low, scope) { return true }
      expr_uses_scope(range.high, scope)
    },
    ast.In(test) => {
      if expr_uses_scope(test.subject, scope) { return true }
      match test.source {
        ast.InList(items) => exprs_use_scope(items, scope),
        else => false,
      }
    },
    ast.Collate(inner, _) => expr_uses_scope(inner, scope),
    ast.Cast(inner, _) => expr_uses_scope(inner, scope),
    ast.Case(node) => {
      if node.subject != null and expr_uses_scope(node.subject ?? ast.Literal(value.SqlNull), scope) { return true }
      for arm in node.arms {
        if expr_uses_scope(arm.condition, scope) { return true }
        if expr_uses_scope(arm.result, scope) { return true }
      }
      if node.otherwise != null {
        return expr_uses_scope(node.otherwise ?? ast.Literal(value.SqlNull), scope)
      }
      false
    },
    ast.Function(call) => exprs_use_scope(call.args, scope),
    ast.Exists(_) => false,
    ast.Scalar(_) => false,
    ast.RowValue(items) => exprs_use_scope(items, scope),
    ast.Raise(_, payload) => if payload != null { expr_uses_scope(payload ?? ast.Literal(value.SqlNull), scope) } else { false },
  }
}

pure starts_with(text: Str, prefix: Str) -> Bool {
  if text.byte_len() < prefix.byte_len() { return false }
  var index = 0
  while index < prefix.byte_len() {
    if text.byte_at(index) != prefix.byte_at(index) { return false }
    index += 1
  }
  true
}

pure is_known_unsupported_tvf(key: Str) -> Bool {
  key == "json_tree" or key == "jsonb_each" or key == "jsonb_tree" or key == "fts5vocab" or key == "generate_series" or starts_with(key, "pragma_")
}
proc compile_function_source(ctx: CompileContext, base: Int, fs: ast.FunctionSource, left_scope: relation.Scope?) -> Result[CompiledSource, failure.DbError] {
  let key = ascii_fold(fs.name.name)
  if key == "json_each" {
    if fs.args.len() > 2 {
      return Err(failure.DbError.Sql(message: "too many arguments on json_each() - max 2"))
    }
    let arg_scopes: List[relation.Scope] = if left_scope != null { [left_scope ?? empty_scope()] } else { [] }
    var subs: List[SubqueryEntry] = []
    var compiled_args: List[ast.Expr] = []
    for arg in fs.args {
      let compiled = compile_expr(ctx, base + subs.len(), arg, arg_scopes, true, false)?
      subs = subs + compiled.subs
      compiled_args += [compiled.expr]
    }
    let source_name = if fs.alias != null { fs.alias ?? fs.name.name } else { fs.name.name }
    let names = ["key", "value", "type", "atom", "id", "parent", "fullkey", "path"]
    var scope_columns: List[relation.ScopeColumn] = []
    for column_name in names {
      scope_columns += [relation.ScopeColumn(source: source_name, name: column_name, affinity: value.NoAffinity, collation: value.Binary, hidden: false, rowid: false)]
    }
    scope_columns += [relation.ScopeColumn(source: source_name, name: "rowid", affinity: value.IntegerAffinity, collation: value.Binary, hidden: false, rowid: true)]
    let scope = relation.Scope(columns: scope_columns)
    let entries = scope_star_entries(scope, source_name)
    var correlated = false
    if left_scope != null {
      correlated = exprs_use_scope(fs.args, left_scope ?? empty_scope())
    }
    let info = FunctionPlan(name: "json_each", args: compiled_args, source_name: source_name, correlated: correlated)
    return Ok(CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseFunction(info), star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)], subs: subs))
  }
  if key == "pragma_table_info" or key == "pragma_table_xinfo" {
    if fs.args.len() > 2 {
      return Err(failure.DbError.Sql(message: f"too many arguments on {key}() - max 2"))
    }
    let arg_scopes: List[relation.Scope] = if left_scope != null { [left_scope ?? empty_scope()] } else { [] }
    var subs: List[SubqueryEntry] = []
    var compiled_args: List[ast.Expr] = []
    for arg in fs.args {
      let compiled = compile_expr(ctx, base + subs.len(), arg, arg_scopes, true, false)?
      subs = subs + compiled.subs
      compiled_args += [compiled.expr]
    }
    let source_name = if fs.alias != null { fs.alias ?? fs.name.name } else { fs.name.name }
    var names = ["cid", "name", "type", "notnull", "dflt_value", "pk"]
    if key == "pragma_table_xinfo" {
      names += ["hidden"]
    }
    var scope_columns: List[relation.ScopeColumn] = []
    for column_name in names {
      scope_columns += [relation.ScopeColumn(source: source_name, name: column_name, affinity: value.NoAffinity, collation: value.Binary, hidden: false, rowid: false)]
    }
    scope_columns += [relation.ScopeColumn(source: source_name, name: "rowid", affinity: value.IntegerAffinity, collation: value.Binary, hidden: false, rowid: true)]
    let scope = relation.Scope(columns: scope_columns)
    let entries = scope_star_entries(scope, source_name)
    var correlated = false
    if left_scope != null {
      correlated = exprs_use_scope(fs.args, left_scope ?? empty_scope())
    }
    let info = FunctionPlan(name: key, args: compiled_args, source_name: source_name, correlated: correlated)
    return Ok(CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseFunction(info), star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)], subs: subs))
  }
  if is_known_unsupported_tvf(key) {
    return Err(failure.DbError.Unsupported(feature: "table-valued function", message: "table-valued function " + fs.name.name + " is not supported"))
  }
  let display = if fs.name.schema != null { (fs.name.schema ?? "") + "." + fs.name.name } else { fs.name.name }
  Err(failure.DbError.Sql(message: "no such table: " + display))
}

pure plan_of(base: SourceBase) -> SourcePlan {
  match base {
    BaseNone => PlanNone,
    BaseTable(info) => PlanTable(TableSourcePlan(table: info.table, seek_rowid: null, probe: null, direction: tree.Forward, start_rowid: null, end_rowid: null, filters: [])),
    BaseSystem => PlanSystem,
    BaseSystemTemp => PlanSystemTemp,
    BaseView(info) => PlanView(info.inner),
    BaseSubquery(info) => PlanSubquery(info),
    BaseFunction(info) => PlanFunction(info),
    BaseJoin(info) => PlanJoin(info),
    BaseWorking => PlanWorking,
    BaseCteRecursion(info) => PlanCteRecursion(info),
  }
}

proc compile_join_source(ctx: CompileContext, base: Int, join: ast.JoinSource, as_right_operand: Bool) -> Result[CompiledSource, failure.DbError] {
  if join.alias != null {
    return Err(failure.DbError.Unsupported(feature: "aliased parenthesized join", message: "an alias on a parenthesized join is not supported"))
  }
  if join.natural and (join.on != null or join.using_columns.len() > 0) {
    return Err(failure.DbError.Sql(message: "a NATURAL join may not have an ON or USING clause"))
  }
  let left = compile_source(ctx, base, join.left, null)?
  let right = compile_source(ctx, base + left.subs.len(), join.right, left.scope)?
  let prefer_right = match join.kind {
    ast.RightJoin => true,
    else => false,
  }
  let current_right_full = match join.kind {
    ast.RightJoin => true,
    ast.FullJoin => true,
    else => false,
  }
  let ambiguous_left = current_right_full or left.has_right_full
  let layout = join_layout.layout_join(left.scope, right.scope, left.display_names, right.display_names, left.needs_unique, right.needs_unique, left.star_sources, right.star_sources, join.natural, join.using_columns, prefer_right, ambiguous_left, as_right_operand, current_right_full)?
  var on_subs: List[SubqueryEntry] = []
  var on_expr: ast.Expr? = null
  if join.on != null {
    let raw_on = join.on ?? ast.Literal(value.SqlNull)
    let compiled = compile_expr(ctx, base + left.subs.len() + right.subs.len(), raw_on, [layout.scope], true, false)?
    on_subs = compiled.subs
    on_expr = compiled.expr
  }
  let using_plan = join_layout.using_test(layout, left.scope, right.scope)
  var right_correlated = false
  match right.base {
    BaseFunction(info) => { right_correlated = info.correlated },
    else => {},
  }
  let lateral_outer = match join.kind {
    ast.RightJoin => true,
    ast.FullJoin => true,
    else => false,
  }
  if lateral_outer and right_correlated {
    return Err(failure.DbError.Unsupported(feature: "lateral table-valued function", message: "RIGHT or FULL JOIN with a correlated table-valued function on the right is not supported"))
  }
  let left_plan = plan_of(left.base)
  let right_plan = plan_of(right.base)
  var keys: List[JoinKeyPlan] = []
  if on_expr != null {
    keys = extract_join_keys(on_expr ?? ast.Literal(value.SqlNull), left.scope, right.scope)
  }
  let plan = JoinPlan(kind: join.kind, layout: layout, left: left_plan, right: right_plan, left_scope: left.scope, right_scope: right.scope, left_env: make_env_split(left.scope), on_env: make_env_split(layout.scope), on: on_expr, using_scope: using_plan.scope, using_expr: using_plan.expr, right_correlated: right_correlated, keys: keys)
  let compiled_subs = left.subs + right.subs + on_subs
  Ok(CompiledSource(scope: layout.scope, display_names: layout.display_names, needs_unique: layout.needs_unique, has_right_full: current_right_full or left.has_right_full or right.has_right_full, source_name: null, base: BaseJoin(plan), star_all: layout.star_all, star_sources: layout.star_sources, subs: compiled_subs))
}

proc compile_from_select_source(ctx: CompileContext, ss: ast.SelectSource) -> Result[CompiledSource, failure.DbError] {
  let plan = compile_nested_plan(ctx, ss.select, ctx.outer_scopes)?
  var base_names: List[Str] = []
  for column in plan.columns {
    base_names += [column.name]
  }
  let names = disambiguate_names(base_names)
  let source_name: Str? = ss.alias
  var scope_columns: List[relation.ScopeColumn] = []
  var index = 0
  while index < plan.columns.len() {
    let meta = plan.columns[index]
    let name = names[index]
    scope_columns += [relation.ScopeColumn(source: source_name, name: name, affinity: meta.affinity, collation: meta.collation, hidden: false, rowid: false)]
    index += 1
  }
  let scope = relation.Scope(columns: scope_columns)
  var entries: List[join_layout.StarEntry] = []
  for column in scope.columns {
    entries += [join_layout.StarEntry(name: column.name, key_name: column.name, source: source_name, affinity: column.affinity, collation: column.collation, value_index: entries.len(), needs_unique: false)]
  }
  let star_source_name = source_name ?? ""
  Ok(CompiledSource(scope: scope, display_names: names, needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseSubquery(plan), star_all: entries, star_sources: [join_layout.StarSource(source: star_source_name, entries: entries)], subs: []))
}

proc compile_source(ctx: CompileContext, base: Int, source: ast.Source?, left_scope: relation.Scope?) -> Result[CompiledSource, failure.DbError] {
  if source == null {
    return Ok(CompiledSource(scope: empty_scope(), display_names: [], needs_unique: [], has_right_full: false, source_name: null, base: BaseNone, star_all: [], star_sources: [], subs: []))
  }
  match source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex)) {
    ast.FromTable(ts) => compile_table_source(ctx, ts),
    ast.FromSelect(ss) => compile_from_select_source(ctx, ss),
    ast.FromFunction(fs) => compile_function_source(ctx, base, fs, left_scope),
    ast.FromJoin(join) => compile_join_source(ctx, base, join, left_scope != null),
  }
}

pure column_is_rowid_target(expr: ast.Expr, table: schema.Table, scope: relation.Scope) -> Bool {
  if table.body.without_rowid { return false }
  match expr {
    ast.Collate(inner, _) => column_is_rowid_target(inner, table, scope),
    ast.Column(reference) => {
      match resolve_column_ref(reference, [scope]) {
        Ok(ColumnFound(_, position, is_rowid)) => {
          if is_rowid { return true }
          let alias = table.rowid_alias
          if alias != null {
            if position == (alias ?? -1) { return true }
          }
          false
        },
        else => false,
      }
    },
    else => false,
  }
}

pure int_constant(expr: ast.Expr, parameters: List[value.Value]) -> Int? {
  match expr {
    ast.Literal(value.SqlInt(integer)) => {
      let out: Int? = integer
      out
    },
    ast.Literal(value.SqlReal(real_value)) => float_exact_integer(real_value),
    ast.Boolean(flag) => {
      let out: Int? = if flag { 1 } else { 0 }
      out
    },
    ast.Parameter(index) => {
      if index >= 1 and index <= parameters.len() {
        match parameters[index - 1] {
          value.SqlInt(integer) => {
            let out: Int? = integer
            return out
          },
          value.SqlReal(real_value) => return float_exact_integer(real_value),
          else => return null,
        }
      }
      null
    },
    ast.Unary(ast.Identity, inner) => int_constant(inner, parameters),
    ast.Unary(ast.Negate, inner) => {
      let inner_value = int_constant(inner, parameters)
      if inner_value == null { return null }
      let integer = inner_value ?? 0
      if integer == -9223372036854775807 - 1 { return null }
      let out: Int? = -integer
      out
    },
    ast.Collate(inner, _) => int_constant(inner, parameters),
    else => null,
  }
}

pure seek_from_filter(filter: ast.Expr, table: schema.Table, scope: relation.Scope, parameters: List[value.Value]) -> Int? {
  match filter {
    ast.Binary(ast.LogicalAnd, left, right) => {
      let left_seek = seek_from_filter(left, table, scope, parameters)
      if left_seek != null { return left_seek }
      return seek_from_filter(right, table, scope, parameters)
    },
    ast.Binary(ast.Equal, left, right) => {
      if column_is_rowid_target(left, table, scope) {
        return int_constant(right, parameters)
      }
      if column_is_rowid_target(right, table, scope) {
        return int_constant(left, parameters)
      }
      null
    },
    else => null,
  }
}

pure split_and_conjuncts(expr: ast.Expr) -> List[ast.Expr] {
  var out: List[ast.Expr] = []
  var stack: List[ast.Expr] = [expr]
  while stack.len() > 0 {
    let top = stack[stack.len() - 1]
    stack = stack[..stack.len() - 1]
    match top {
      ast.Binary(ast.LogicalAnd, left, right) => {
        stack += [right]
        stack += [left]
      },
      else => out += [top],
    }
  }
  out
}

pure join_key_pair(l: ast.Expr, r: ast.Expr, left_scope: relation.Scope, right_scope: relation.Scope) -> JoinKeyPlan? {
  let lf = fast_expr.compile(l, [left_scope], [])
  if lf == null { return null }
  let cross_left = fast_expr.compile(l, [right_scope], [])
  if cross_left != null { return null }
  let rf = fast_expr.compile(r, [right_scope], [])
  if rf == null { return null }
  let cross_right = fast_expr.compile(r, [left_scope], [])
  if cross_right != null { return null }
  let affinity_kind = fast_expr.compare_affinity_of(lf, rf)
  match affinity_kind {
    value.TextAffinity => return null,
    else => {},
  }
  let collation_kind = fast_expr.compare_collation_of(lf, rf)
  if collation_kind == null { return null }
  let out: JoinKeyPlan? = JoinKeyPlan(left: lf, right: rf, affinity: affinity_kind, collation: collation_kind ?? value.Binary)
  out
}

pure extract_join_keys(on: ast.Expr, left_scope: relation.Scope, right_scope: relation.Scope) -> List[JoinKeyPlan] {
  var keys: List[JoinKeyPlan] = []
  for conjunct in split_and_conjuncts(on) {
    match conjunct {
      ast.Binary(ast.Equal, l, r) => {
        var chosen: JoinKeyPlan? = join_key_pair(l, r, left_scope, right_scope)
        if chosen == null {
          chosen = join_key_pair(r, l, left_scope, right_scope)
        }
        if chosen != null {
          keys += [chosen]
        }
      },
      else => {},
    }
  }
  keys
}

pure source_plan_first_aggregate(plan: SourcePlan) -> Str? {
  match plan {
    PlanJoin(info) => {
      let left_name = source_plan_first_aggregate(info.left)
      if left_name != null { return left_name }
      let right_name = source_plan_first_aggregate(info.right)
      if right_name != null { return right_name }
      if info.on != null { return grouping.first_aggregate_name(info.on ?? ast.Literal(value.SqlNull)) }
      null
    },
    PlanFunction(info) => {
      for arg in info.args {
        let found = grouping.first_aggregate_name(arg)
        if found != null { return found }
      }
      null
    },
    else => null,
  }
}

pure scope_column_expr(scope: relation.Scope, index: Int) -> ast.Expr {
  if index < scope.columns.len() {
    let column = scope.columns[index]
    ast.Column(ast.ColumnRef(schema: null, table: column.source, name: column.name, double_quoted: false))
  } else {
    ast.Literal(value.SqlNull)
  }
}

pure result_exprs_from_output(items: List[OutputItem], scope: relation.Scope) -> List[ast.Expr] {
  var out: List[ast.Expr] = []
  for item in items {
    match item.source {
      OutputCompute(expr) => out += [expr],
      OutputColumn(index) => out += [scope_column_expr(scope, index)],
      OutputGroupKey(_) => out += [ast.Literal(value.SqlNull)],
    }
  }
  out
}

pure first_of(left: Str?, right: Str?) -> Str? {
  if left != null { return left }
  right
}

proc find_window_alias(expr: ast.Expr, source_scope: relation.Scope, aliases: List[AliasBinding], items: List[OutputItem], window_base: Int) -> Result[Str?, failure.DbError] {
  match expr {
    ast.Column(reference) => {
      if reference.table != null or reference.schema != null { return Ok(null) }
      match resolve_column_ref(reference, [source_scope])? {
        ColumnFound(_, _, _) => Ok(null),
        else => {
          let binding = find_named_output(aliases, reference.name)
          if binding == null { return Ok(null) }
          let chosen = binding ?? AliasBinding(name: "", output_index: 0, affinity: value.NoAffinity, collation: value.Binary, raw: null)
          if chosen.output_index >= 0 and chosen.output_index < items.len() {
            match items[chosen.output_index].source {
              OutputCompute(alias_expr) => {
                if window_support.first_window_parameter(alias_expr, window_base) != null {
                  let out: Str? = chosen.name
                  return Ok(out)
                }
              },
              else => {},
            }
          }
          Ok(null)
        },
      }
    },
    ast.Unary(_, inner) => find_window_alias(inner, source_scope, aliases, items, window_base),
    ast.Binary(_, left, right) => {
      let left_found = find_window_alias(left, source_scope, aliases, items, window_base)?
      let right_found = find_window_alias(right, source_scope, aliases, items, window_base)?
      Ok(first_of(left_found, right_found))
    },
    ast.Pattern(test) => {
      let subject = find_window_alias(test.subject, source_scope, aliases, items, window_base)?
      let pattern = find_window_alias(test.pattern, source_scope, aliases, items, window_base)?
      var found = first_of(subject, pattern)
      if test.escape != null {
        let escape_found = find_window_alias(test.escape ?? ast.Literal(value.SqlNull), source_scope, aliases, items, window_base)?
        found = first_of(found, escape_found)
      }
      Ok(found)
    },
    ast.Between(range) => {
      let subject = find_window_alias(range.subject, source_scope, aliases, items, window_base)?
      let low = find_window_alias(range.low, source_scope, aliases, items, window_base)?
      let high = find_window_alias(range.high, source_scope, aliases, items, window_base)?
      Ok(first_of(first_of(subject, low), high))
    },
    ast.In(test) => {
      let subject = find_window_alias(test.subject, source_scope, aliases, items, window_base)?
      match test.source {
        ast.InList(items_in) => {
          var found = subject
          for item in items_in {
            let item_found = find_window_alias(item, source_scope, aliases, items, window_base)?
            found = first_of(found, item_found)
          }
          Ok(found)
        },
        else => Ok(subject),
      }
    },
    ast.Collate(inner, _) => find_window_alias(inner, source_scope, aliases, items, window_base),
    ast.Cast(inner, _) => find_window_alias(inner, source_scope, aliases, items, window_base),
    ast.Case(node) => {
      var found: Str? = null
      if node.subject != null {
        found = find_window_alias(node.subject ?? ast.Literal(value.SqlNull), source_scope, aliases, items, window_base)?
      }
      for arm in node.arms {
        let condition = find_window_alias(arm.condition, source_scope, aliases, items, window_base)?
        found = first_of(found, condition)
        let result = find_window_alias(arm.result, source_scope, aliases, items, window_base)?
        found = first_of(found, result)
      }
      if node.otherwise != null {
        let otherwise = find_window_alias(node.otherwise ?? ast.Literal(value.SqlNull), source_scope, aliases, items, window_base)?
        found = first_of(found, otherwise)
      }
      Ok(found)
    },
    ast.Function(call) => {
      var found: Str? = null
      for arg in call.args {
        let arg_found = find_window_alias(arg, source_scope, aliases, items, window_base)?
        found = first_of(found, arg_found)
      }
      for term in call.order_by {
        let term_found = find_window_alias(term.expr, source_scope, aliases, items, window_base)?
        found = first_of(found, term_found)
      }
      if call.filter != null {
        let filter_found = find_window_alias(call.filter ?? ast.Literal(value.SqlNull), source_scope, aliases, items, window_base)?
        found = first_of(found, filter_found)
      }
      Ok(found)
    },
    ast.RowValue(list) => {
      var found: Str? = null
      for item in list {
        let item_found = find_window_alias(item, source_scope, aliases, items, window_base)?
        found = first_of(found, item_found)
      }
      Ok(found)
    },
    ast.Raise(_, payload) => {
      if payload == null { return Ok(null) }
      find_window_alias(payload ?? ast.Literal(value.SqlNull), source_scope, aliases, items, window_base)
    },
    else => Ok(null),
  }
}

proc compile_offset_value(ctx: CompileContext, source_scope: relation.Scope, expr: ast.Expr) -> Result[value.Value, failure.DbError] {
  let compiled = compile_expr(ctx, 0, expr, [source_scope], false, false)?
  match evaluate_compiled_constant(ctx, compiled.expr, compiled.subs) {
    Ok(item) => Ok(item),
    Err(_) => Ok(value.SqlNull),
  }
}

proc compile_frame_bound(ctx: CompileContext, source_scope: relation.Scope, bound: ast.FrameBound) -> Result[window_ops.FrameBound, failure.DbError] {
  match bound {
    ast.UnboundedPreceding => Ok(window_ops.UnboundedPreceding),
    ast.UnboundedFollowing => Ok(window_ops.UnboundedFollowing),
    ast.CurrentRow => Ok(window_ops.CurrentRow),
    ast.Preceding(expr) => {
      let offset = compile_offset_value(ctx, source_scope, expr)?
      Ok(window_ops.Preceding(offset))
    },
    ast.Following(expr) => {
      let offset = compile_offset_value(ctx, source_scope, expr)?
      Ok(window_ops.Following(offset))
    },
  }
}

proc compile_window_frame(ctx: CompileContext, source_scope: relation.Scope, frame_opt: ast.Frame?) -> Result[window_ops.Frame?, failure.DbError] {
  if frame_opt == null { return Ok(null) }
  let frame = frame_opt ?? ast.Frame(unit: ast.Rows, start: ast.CurrentRow, end: ast.CurrentRow, exclude: ast.ExcludeNoOthers)
  let start = compile_frame_bound(ctx, source_scope, frame.start)?
  let end = compile_frame_bound(ctx, source_scope, frame.end)?
  let built = window_ops.Frame(unit: window_support.frame_unit(frame.unit), start: start, end: end, exclude: window_support.frame_exclude(frame.exclude))
  let out: window_ops.Frame? = built
  Ok(out)
}

proc compile_window_call(ctx: CompileContext, base_in: Int, source_scope: relation.Scope, definition: window_support.WindowCallDef) -> Result[CompiledWindowPass, failure.DbError] {
  let call = definition.call
  let kind = window_support.call_kind(call)?
  var subs: List[SubqueryEntry] = []
  var args: List[ast.Expr] = []
  for arg in call.args {
    let compiled = compile_expr(ctx, base_in + subs.len(), arg, [source_scope], true, false)?
    subs = subs + compiled.subs
    args += [compiled.expr]
  }
  var filter_expr: ast.Expr? = null
  if call.filter != null {
    let compiled = compile_expr(ctx, base_in + subs.len(), call.filter ?? ast.Literal(value.SqlNull), [source_scope], true, false)?
    subs = subs + compiled.subs
    filter_expr = compiled.expr
  }
  let full = [source_scope] + ctx.outer_scopes
  var partitions: List[window_support.PartitionPlan] = []
  for item in definition.spec.partition_by {
    let compiled = compile_expr(ctx, base_in + subs.len(), item, [source_scope], true, false)?
    subs = subs + compiled.subs
    let info = expr_collation_info(compiled.expr, full)?
    let collation = if info.has { info.kind } else { value.Binary }
    partitions += [window_support.PartitionPlan(expr: compiled.expr, collation: collation)]
  }
  var orders: List[window_support.OrderPlan] = []
  for term in definition.spec.order_by {
    let compiled = compile_expr(ctx, base_in + subs.len(), term.expr, [source_scope], true, false)?
    subs = subs + compiled.subs
    let direction = if term.descending { sort.Descending } else { sort.Ascending }
    let nulls = if term.nulls_first != null {
      if term.nulls_first ?? false { sort.NullsFirst } else { sort.NullsLast }
    } else {
      sort.default_nulls(direction)
    }
    let info = expr_collation_info(compiled.expr, full)?
    let collation = if info.has { info.kind } else { value.Binary }
    orders += [window_support.OrderPlan(expr: compiled.expr, collation: collation, direction: direction, nulls: nulls)]
  }
  let frame = compile_window_frame(ctx, source_scope, definition.spec.frame)?
  let collation = if args.len() > 0 { result_collation(args[0], full)? } else { value.Binary }
  let call_plan = window_support.WindowCallPlan(kind: kind, args: args, collation: collation, filter: filter_expr)
  let pass = window_support.WindowPassPlan(partitions: partitions, orders: orders, frame: frame, call: call_plan)
  Ok(CompiledWindowPass(pass: pass, subs: subs))
}

type PushLeaf = {id: Int, names: List[Str], table: schema.Table}
type GatherState = {ok: Bool, leaves: List[PushLeaf], next: Int}
type RefScan = {ok: Bool, leaves: List[Int], has_column: Bool}
type PickResult = {next_join: Int, next_leaf: Int, pick: Int, leaves: List[Int]}
type InjectResult = {source: ast.Source, next_join: Int}
type PushOutcome = {source: ast.Source?, filter: ast.Expr?}

pure leaf_has_column(table: schema.Table, name: Str) -> Bool {
  let folded = ascii_fold(name)
  for column in table.columns {
    if ascii_fold(column.definition.name) == folded { return true }
  }
  is_rowid_name(name) and !table.body.without_rowid
}

pure gather_source(ctx: CompileContext, source: ast.Source, state_in: GatherState) -> GatherState {
  if !state_in.ok { return state_in }
  match source {
    ast.FromTable(ts) => {
      let schema_ok = if ts.table.schema != null { ident_eq(ts.table.schema ?? "", "main") } else { true }
      if !schema_ok { return GatherState(ok: false, leaves: state_in.leaves, next: state_in.next) }
      match ctx.schema.tables.get(ascii_fold(ts.table.name)) {
        Ok(table) => {
          let name = if ts.alias != null { ts.alias ?? table.name } else { table.name }
          let leaf = PushLeaf(id: state_in.next, names: [ascii_fold(name)], table: table)
          GatherState(ok: true, leaves: state_in.leaves + [leaf], next: state_in.next + 1)
        },
        Err(_) => GatherState(ok: false, leaves: state_in.leaves, next: state_in.next),
      }
    },
    ast.FromJoin(join) => {
      let inner_kind = match join.kind {
        ast.InnerJoin => true,
        ast.CrossJoin => true,
        else => false,
      }
      if !inner_kind or join.natural or join.using_columns.len() > 0 or join.alias != null {
        return GatherState(ok: false, leaves: state_in.leaves, next: state_in.next)
      }
      let after_left = gather_source(ctx, join.left, state_in)
      gather_source(ctx, join.right, after_left)
    },
    else => GatherState(ok: false, leaves: state_in.leaves, next: state_in.next),
  }
}

pure find_leaf_by_name(leaves: List[PushLeaf], name: Str) -> Int {
  let folded = ascii_fold(name)
  for leaf in leaves {
    for candidate in leaf.names {
      if candidate == folded { return leaf.id }
    }
  }
  -1
}

pure scan_refs(expr: ast.Expr, leaves: List[PushLeaf], state_in: RefScan) -> RefScan {
  if !state_in.ok { return state_in }
  match expr {
    ast.Literal(_) => state_in,
    ast.Boolean(_) => state_in,
    ast.Parameter(_) => state_in,
    ast.Column(reference) => {
      let schema_ok = if reference.schema != null { ident_eq(reference.schema ?? "", "main") } else { true }
      if !schema_ok { return RefScan(ok: false, leaves: state_in.leaves, has_column: state_in.has_column) }
      if reference.table != null {
        let leaf_id = find_leaf_by_name(leaves, reference.table ?? "")
        if leaf_id < 0 or leaf_id >= leaves.len() {
          return RefScan(ok: false, leaves: state_in.leaves, has_column: state_in.has_column)
        }
        if !leaf_has_column(leaves[leaf_id].table, reference.name) {
          return RefScan(ok: false, leaves: state_in.leaves, has_column: state_in.has_column)
        }
        return RefScan(ok: true, leaves: state_in.leaves + [leaf_id], has_column: true)
      }
      var matched_leaf = -1
      var matched_count = 0
      for leaf in leaves {
        if leaf_has_column(leaf.table, reference.name) {
          matched_leaf = leaf.id
          matched_count += 1
        }
      }
      if matched_count == 1 {
        RefScan(ok: true, leaves: state_in.leaves + [matched_leaf], has_column: true)
      } else if matched_count == 0 and reference.double_quoted {
        state_in
      } else {
        RefScan(ok: false, leaves: state_in.leaves, has_column: state_in.has_column)
      }
    },
    ast.Unary(_, inner) => scan_refs(inner, leaves, state_in),
    ast.Binary(op, left, right) => {
      match op {
        ast.JsonExtract => return RefScan(ok: false, leaves: state_in.leaves, has_column: state_in.has_column),
        ast.JsonExtractText => return RefScan(ok: false, leaves: state_in.leaves, has_column: state_in.has_column),
        else => {},
      }
      let after_left = scan_refs(left, leaves, state_in)
      scan_refs(right, leaves, after_left)
    },
    ast.Between(range) => {
      let after_subject = scan_refs(range.subject, leaves, state_in)
      let after_low = scan_refs(range.low, leaves, after_subject)
      scan_refs(range.high, leaves, after_low)
    },
    ast.In(test) => match test.source {
      ast.InList(items) => {
        var current = scan_refs(test.subject, leaves, state_in)
        for item in items {
          current = scan_refs(item, leaves, current)
        }
        current
      },
      else => RefScan(ok: false, leaves: state_in.leaves, has_column: state_in.has_column),
    },
    ast.Collate(inner, _) => scan_refs(inner, leaves, state_in),
    else => RefScan(ok: false, leaves: state_in.leaves, has_column: state_in.has_column),
  }
}

pure count_joins(source: ast.Source) -> Int {
  match source {
    ast.FromJoin(join) => 1 + count_joins(join.left) + count_joins(join.right),
    else => 0,
  }
}

pure list_has_int(values: List[Int], item: Int) -> Bool {
  for existing in values {
    if existing == item { return true }
  }
  false
}

pure subset_contains(haystack: List[Int], needles: List[Int]) -> Bool {
  for needle in needles {
    if !list_has_int(haystack, needle) { return false }
  }
  true
}

pure pick_join(source: ast.Source, targets: List[Int], next_join: Int, next_leaf: Int) -> PickResult {
  match source {
    ast.FromTable(_) => PickResult(next_join: next_join, next_leaf: next_leaf + 1, pick: -1, leaves: [next_leaf]),
    ast.FromJoin(join) => {
      let left_res = pick_join(join.left, targets, next_join + 1, next_leaf)
      let right_res = pick_join(join.right, targets, left_res.next_join, left_res.next_leaf)
      let leaves_all = left_res.leaves + right_res.leaves
      if left_res.pick >= 0 {
        PickResult(next_join: right_res.next_join, next_leaf: right_res.next_leaf, pick: left_res.pick, leaves: leaves_all)
      } else if right_res.pick >= 0 {
        PickResult(next_join: right_res.next_join, next_leaf: right_res.next_leaf, pick: right_res.pick, leaves: leaves_all)
      } else if subset_contains(leaves_all, targets) {
        PickResult(next_join: right_res.next_join, next_leaf: right_res.next_leaf, pick: next_join, leaves: leaves_all)
      } else {
        PickResult(next_join: right_res.next_join, next_leaf: right_res.next_leaf, pick: -1, leaves: leaves_all)
      }
    },
    else => PickResult(next_join: next_join, next_leaf: next_leaf, pick: -1, leaves: []),
  }
}

pure inject_on(source: ast.Source, additions: List[List[ast.Expr]], join_index: Int) -> InjectResult {
  match source {
    ast.FromJoin(join) => {
      let left_res = inject_on(join.left, additions, join_index + 1)
      let right_res = inject_on(join.right, additions, left_res.next_join)
      var new_on = join.on
      var added: List[ast.Expr] = []
      if join_index < additions.len() { added = additions[join_index] }
      for conjunct in added {
        if new_on == null {
          new_on = conjunct
        } else {
          new_on = ast.Binary(ast.LogicalAnd, new_on ?? conjunct, conjunct)
        }
      }
      let rebuilt = ast.JoinSource(kind: join.kind, natural: join.natural, left: left_res.source, right: right_res.source, on: new_on, using_columns: join.using_columns, alias: join.alias)
      InjectResult(source: ast.FromJoin(rebuilt), next_join: right_res.next_join)
    },
    else => InjectResult(source: source, next_join: join_index),
  }
}

proc push_where_conjuncts(ctx: CompileContext, source: ast.Source, filter: ast.Expr) -> PushOutcome {
  let gather = gather_source(ctx, source, GatherState(ok: true, leaves: [], next: 0))
  if !gather.ok or gather.leaves.len() < 2 { return PushOutcome(source: source, filter: filter) }
  let joins = count_joins(source)
  if joins == 0 { return PushOutcome(source: source, filter: filter) }
  let conjuncts = split_and_conjuncts(filter)
  var additions: List[List[ast.Expr]] = []
  var counter = 0
  while counter < joins {
    additions += [[]]
    counter += 1
  }
  var remaining: List[ast.Expr] = []
  var pushed_any = false
  for conjunct in conjuncts {
    let scan = scan_refs(conjunct, gather.leaves, RefScan(ok: true, leaves: [], has_column: false))
    if scan.ok and scan.has_column and scan.leaves.len() > 0 {
      let pick = pick_join(source, scan.leaves, 0, 0)
      if pick.pick >= 0 and pick.pick < additions.len() {
        var chosen = additions[pick.pick]
        chosen += [conjunct]
        additions = additions[..pick.pick] + [chosen] + additions[pick.pick + 1..]
        pushed_any = true
      } else {
        remaining += [conjunct]
      }
    } else {
      remaining += [conjunct]
    }
  }
  if !pushed_any { return PushOutcome(source: source, filter: filter) }
  let injected = inject_on(source, additions, 0)
  var remaining_filter: ast.Expr? = null
  for conjunct in remaining {
    if remaining_filter == null {
      remaining_filter = conjunct
    } else {
      remaining_filter = ast.Binary(ast.LogicalAnd, remaining_filter ?? conjunct, conjunct)
    }
  }
  PushOutcome(source: injected.source, filter: remaining_filter)
}

pure split_outer_scopes(scopes: List[relation.Scope]) -> List[relation.Scope] {
  var out: List[relation.Scope] = []
  for scope in scopes {
    let split = make_env_split(scope)
    for part in split.scopes { out += [part] }
  }
  out
}

pure compare_pair_affinity(left: value.Affinity, right: value.Affinity) -> value.Affinity {
  fast_expr.compare_pair_affinity(left, right)
}

pure probe_is_numeric(kind: value.Affinity) -> Bool {
  match kind { value.NumericAffinity => true, value.IntegerAffinity => true, value.RealAffinity => true, else => false }
}

pure probe_column(expr: ast.Expr, table: schema.Table, scope: relation.Scope) -> Int? {
  match expr {
    ast.Column(reference) => {
      match resolve_column_ref(reference, [scope]) {
        Ok(found) => match found {
          ColumnFound(depth, position, is_rowid) => {
            if depth != 0 or is_rowid { return null }
            if position < 0 or position >= table.columns.len() { return null }
            if table.rowid_alias != null and position == (table.rowid_alias ?? -1) { return null }
            let out: Int? = position
            out
          },
          else => null,
        },
        Err(_) => null,
      }
    },
    else => null,
  }
}

proc make_probe_atom(kind: Int, column: Int, rhs: ast.Expr, inclusive: Bool, table: schema.Table, scope: relation.Scope, scopes: List[relation.Scope]) -> ProbeAtom? {
  if subquery.contains_marker(rhs) { return null }
  if expr_uses_scope(rhs, scope) { return null }
  let compiled = fast_expr.compile(rhs, scopes, [])
  if compiled == null { return null }
  let fast = compiled
  let column_meta = table.columns[column]
  let rhs_affinity = fast_expr.operand_affinity(fast)
  let rhs_explicit = fast_expr.operand_explicit(fast)
  let cmp_affinity = compare_pair_affinity(column_meta.affinity, rhs_affinity)
  if probe_is_numeric(cmp_affinity) and !probe_is_numeric(column_meta.affinity) { return null }
  var collation: value.Collation = column_meta.collation
  if rhs_explicit {
    match parse_collation(fast_expr.operand_collation(fast) ?? "") {
      Ok(parsed) => { collation = parsed },
      Err(_) => { return null },
    }
  }
  let atom: ProbeAtom? = ProbeAtom(kind: kind, column: column, fast: fast, affinity: cmp_affinity, collation: collation, inclusive: inclusive, items: [])
  atom
}

proc make_is_null_atom(column: Int, table: schema.Table) -> ProbeAtom? {
  let literal = ast.Literal(value.SqlNull)
  let compiled = fast_expr.compile(literal, [], [])
  if compiled == null { return null }
  let fast = compiled
  let column_meta = table.columns[column]
  let atom: ProbeAtom? = ProbeAtom(kind: 4, column: column, fast: fast, affinity: column_meta.affinity, collation: column_meta.collation, inclusive: true, items: [])
  atom
}

proc make_in_atom(column: Int, items: List[ast.Expr], table: schema.Table, scope: relation.Scope, scopes: List[relation.Scope]) -> ProbeAtom? {
  var compiled_items: List[fast_expr.FExpr] = []
  for item in items {
    if subquery.contains_marker(item) { return null }
    if expr_uses_scope(item, scope) { return null }
    let compiled = fast_expr.compile(item, scopes, [])
    if compiled == null { return null }
    compiled_items += [compiled]
  }
  let column_meta = table.columns[column]
  let empty = fast_expr.compile(ast.Literal(value.SqlNull), [], [])
  if empty == null { return null }
  let atom: ProbeAtom? = ProbeAtom(kind: 3, column: column, fast: empty, affinity: column_meta.affinity, collation: column_meta.collation, inclusive: true, items: compiled_items)
  atom
}

proc collect_probe_atoms(filter: ast.Expr, table: schema.Table, scope: relation.Scope, scopes: List[relation.Scope]) -> List[ProbeAtom] {
  var atoms: List[ProbeAtom] = []
  for conjunct in split_and_conjuncts(filter) {
    match conjunct {
      ast.Unary(ast.IsNullTest, inner) => {
        let col_opt = probe_column(inner, table, scope)
        if col_opt != null {
          let atom = make_is_null_atom(col_opt ?? 0, table)
          if atom != null { atoms += [atom] }
        }
      },
      ast.Binary(op, left, right) => {
        match op {
          ast.Equal => {
            let lcol = probe_column(left, table, scope)
            if lcol != null {
              let atom = make_probe_atom(0, lcol ?? 0, right, true, table, scope, scopes)
              if atom != null { atoms += [atom] }
            } else {
              let rcol = probe_column(right, table, scope)
              if rcol != null {
                let atom = make_probe_atom(0, rcol ?? 0, left, true, table, scope, scopes)
                if atom != null { atoms += [atom] }
              }
            }
          },
          ast.Less => {
            let lcol = probe_column(left, table, scope)
            if lcol != null {
              let atom = make_probe_atom(2, lcol ?? 0, right, false, table, scope, scopes)
              if atom != null { atoms += [atom] }
            } else {
              let rcol = probe_column(right, table, scope)
              if rcol != null {
                let atom = make_probe_atom(1, rcol ?? 0, left, false, table, scope, scopes)
                if atom != null { atoms += [atom] }
              }
            }
          },
          ast.LessEqual => {
            let lcol = probe_column(left, table, scope)
            if lcol != null {
              let atom = make_probe_atom(2, lcol ?? 0, right, true, table, scope, scopes)
              if atom != null { atoms += [atom] }
            } else {
              let rcol = probe_column(right, table, scope)
              if rcol != null {
                let atom = make_probe_atom(1, rcol ?? 0, left, true, table, scope, scopes)
                if atom != null { atoms += [atom] }
              }
            }
          },
          ast.Greater => {
            let lcol = probe_column(left, table, scope)
            if lcol != null {
              let atom = make_probe_atom(1, lcol ?? 0, right, false, table, scope, scopes)
              if atom != null { atoms += [atom] }
            } else {
              let rcol = probe_column(right, table, scope)
              if rcol != null {
                let atom = make_probe_atom(2, rcol ?? 0, left, false, table, scope, scopes)
                if atom != null { atoms += [atom] }
              }
            }
          },
          ast.GreaterEqual => {
            let lcol = probe_column(left, table, scope)
            if lcol != null {
              let atom = make_probe_atom(1, lcol ?? 0, right, true, table, scope, scopes)
              if atom != null { atoms += [atom] }
            } else {
              let rcol = probe_column(right, table, scope)
              if rcol != null {
                let atom = make_probe_atom(2, rcol ?? 0, left, true, table, scope, scopes)
                if atom != null { atoms += [atom] }
              }
            }
          },
          ast.Is => {
            match right {
              ast.Literal(value.SqlNull) => {
                let lcol = probe_column(left, table, scope)
                if lcol != null {
                  let atom = make_is_null_atom(lcol ?? 0, table)
                  if atom != null { atoms += [atom] }
                }
              },
              else => {},
            }
          },
          else => {},
        }
      },
      ast.Between(range) => {
        if !range.negated {
          let lcol = probe_column(range.subject, table, scope)
          if lcol != null {
            let column = lcol ?? 0
            let low_atom = make_probe_atom(1, column, range.low, true, table, scope, scopes)
            if low_atom != null { atoms += [low_atom] }
            let high_atom = make_probe_atom(2, column, range.high, true, table, scope, scopes)
            if high_atom != null { atoms += [high_atom] }
          }
        }
      },
      ast.In(test) => {
        if !test.negated {
          let lcol = probe_column(test.subject, table, scope)
          if lcol != null {
            match test.source {
              ast.InList(items) => {
                let atom = make_in_atom(lcol ?? 0, items, table, scope, scopes)
                if atom != null { atoms += [atom] }
              },
              else => {},
            }
          }
        }
      },
      else => {},
    }
  }
  atoms
}

pure index_probe_from_atoms(index: schema.Index, parts: List[ordering.KeyPart], atoms: List[ProbeAtom]) -> IndexProbePlan? {
  let declared = index.keys.len()
  if declared == 0 or parts.len() < declared { return null }
  var equality: List[ProbeValue] = []
  var in_values: List[ProbeValue] = []
  var has_range = false
  var lower: ProbeValue? = null
  var lower_inclusive = false
  var upper: ProbeValue? = null
  var upper_inclusive = false
  var stop = false
  var j = 0
  while !stop and j < declared {
    let key = index.keys[j]
    let key_col = key.column
    if key_col == null {
      stop = true
    } else {
      let col = key_col ?? -1
      let coll = key.collation
      var eq_atom: ProbeAtom? = null
      var null_atom: ProbeAtom? = null
      var in_atom: ProbeAtom? = null
      var low_atom: ProbeAtom? = null
      var high_atom: ProbeAtom? = null
      for atom in atoms {
        if atom.column == col and atom.collation == coll {
          match atom.kind {
            0 => { if eq_atom == null { eq_atom = atom } },
            4 => { if null_atom == null { null_atom = atom } },
            3 => { if in_atom == null { in_atom = atom } },
            1 => { if low_atom == null { low_atom = atom } },
            2 => { if high_atom == null { high_atom = atom } },
            else => {},
          }
        }
      }
      if in_values.len() == 0 and !has_range {
        if eq_atom != null {
          equality += [ProbeValue(fast: eq_atom.fast, affinity: eq_atom.affinity, allow_null: false)]
          j += 1
        } else if null_atom != null {
          equality += [ProbeValue(fast: null_atom.fast, affinity: null_atom.affinity, allow_null: true)]
          j += 1
        } else if in_atom != null {
          for item_fast in in_atom.items {
            in_values += [ProbeValue(fast: item_fast, affinity: in_atom.affinity, allow_null: false)]
          }
          j += 1
          stop = true
        } else if key.descending {
          stop = true
        } else {
          if low_atom != null {
            lower = ProbeValue(fast: low_atom.fast, affinity: low_atom.affinity, allow_null: false)
            lower_inclusive = low_atom.inclusive
          }
          if high_atom != null {
            upper = ProbeValue(fast: high_atom.fast, affinity: high_atom.affinity, allow_null: false)
            upper_inclusive = high_atom.inclusive
          }
          if lower != null or upper != null {
            has_range = true
            j += 1
          }
          stop = true
        }
      } else {
        stop = true
      }
    }
  }
  if equality.len() == 0 and in_values.len() == 0 and !has_range { return null }
  let plan: IndexProbePlan? = IndexProbePlan(index: index, key_parts: parts, equality: equality, in_values: in_values, has_range: has_range, lower: lower, lower_inclusive: lower_inclusive, upper: upper, upper_inclusive: upper_inclusive)
  plan
}

proc choose_index_probe(ctx: CompileContext, table: schema.Table, filter: ast.Expr, scope: relation.Scope) -> IndexProbePlan? {
  let scopes = split_outer_scopes(ctx.outer_scopes)
  let atoms = collect_probe_atoms(filter, table, scope, scopes)
  if atoms.len() == 0 { return null }
  var best: IndexProbePlan? = null
  var best_score = 0
  for index in table.indexes {
    if index.filter != null or index.automatic { continue }
    if index.root_page == 0 or index.root_page == table.root_page { continue }
    var has_expr = false
    for key in index.keys {
      if key.column == null { has_expr = true }
    }
    if has_expr { continue }
    match catalog.index_key_parts(table, index) {
      Ok(parts) => {
        let built = index_probe_from_atoms(index, parts, atoms)
        if built != null {
          var score = built.equality.len() * 4
          if built.in_values.len() > 0 { score += 3 }
          if built.has_range { score += 2 }
          if score > best_score {
            best_score = score
            best = built
          }
        }
      },
      Err(_) => {},
    }
  }
  best
}

pure unique_sorted_ints(values: List[Int]) -> List[Int] {
  var out: List[Int] = []
  for item in values {
    if out.len() == 0 or out[out.len() - 1] != item { out += [item] }
  }
  out
}

pure convert_probe_value(item: value.Value, affinity_kind: value.Affinity) -> value.Value {
  match affinity_kind {
    value.NumericAffinity => affinity.comparison_pair(affinity_kind, item, item).left,
    value.IntegerAffinity => affinity.comparison_pair(affinity_kind, item, item).left,
    value.RealAffinity => affinity.comparison_pair(affinity_kind, item, item).left,
    value.TextAffinity => affinity.comparison_pair(affinity_kind, value.SqlText(b""), item).right,
    else => affinity.comparison_pair(affinity_kind, item, item).left,
  }
}

pure probe_is_null(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true,
    value.SqlReal(real_value) => number.real_is_nan(real_value),
    else => false,
  }
}

proc probe_value_now(pv: ProbeValue, runtime: SourceRuntime) -> value.Value {
  let raw = fast_expr.eval(pv.fast, runtime.outer_rows, runtime.parameters)
  convert_probe_value(raw, pv.affinity)
}

type ProbeResult = {rowids: List[Int], overflow: Bool}

proc probe_candidates(probe: IndexProbePlan, runtime: SourceRuntime, cap: Int) -> Result[ProbeResult, failure.DbError] {
  var eq_vals: List[value.Value] = []
  for pv in probe.equality {
    let target = probe_value_now(pv, runtime)
    if probe_is_null(target) and !pv.allow_null { return Ok(ProbeResult(rowids: [], overflow: false)) }
    eq_vals += [target]
  }
  var lower_val: value.Value? = null
  var upper_val: value.Value? = null
  if probe.has_range {
    let lower_opt = probe.lower
    if lower_opt != null {
      let lv = probe_value_now(lower_opt, runtime)
      if probe_is_null(lv) { return Ok(ProbeResult(rowids: [], overflow: false)) }
      lower_val = lv
    }
    let upper_opt = probe.upper
    if upper_opt != null {
      let uv = probe_value_now(upper_opt, runtime)
      if probe_is_null(uv) { return Ok(ProbeResult(rowids: [], overflow: false)) }
      upper_val = uv
    }
  }
  var rowids: List[Int] = []
  let attempt = try {
    if probe.in_values.len() > 0 {
      for pv in probe.in_values {
        let alt = probe_value_now(pv, runtime)
        if !probe_is_null(alt) {
          var targets = eq_vals
          targets += [alt]
          let prefix_len = eq_vals.len() + 1
          for rec in index_tree.seek_scan(runtime.snapshot, probe.index.root_page, probe.key_parts, targets, runtime.max_payload) {
            var ok = true
            var pos = 0
            while pos < prefix_len {
              if pos >= rec.values.len() or value_compare.compare_values(rec.values[pos], targets[pos], probe.key_parts[pos].collation) != 0 {
                ok = false
                break
              }
              pos += 1
            }
            if !ok { break }
            if rec.values.len() > 0 {
              match rec.values[rec.values.len() - 1] {
                value.SqlInt(r) => {
                  rowids += [r]
                  if rowids.len() > cap { return Ok(ProbeResult(rowids: [], overflow: true)) }
                },
                else => {},
              }
            }
          }
        }
      }
    } else {
      let eq_len = eq_vals.len()
      var targets = eq_vals
      if probe.has_range {
        if lower_val != null {
          let lv = lower_val ?? value.SqlNull
          targets += [lv]
        }
      }
      let seek_target = targets
      for rec in index_tree.seek_scan(runtime.snapshot, probe.index.root_page, probe.key_parts, seek_target, runtime.max_payload) {
        var ok = true
        var pos = 0
        while pos < eq_len {
          if pos >= rec.values.len() or value_compare.compare_values(rec.values[pos], eq_vals[pos], probe.key_parts[pos].collation) != 0 {
            ok = false
            break
          }
          pos += 1
        }
        if !ok { break }
        if probe.has_range {
          if rec.values.len() <= eq_len { break }
          let key_val = rec.values[eq_len]
          let key_coll = probe.key_parts[eq_len].collation
          if lower_val != null {
            let lv = lower_val ?? value.SqlNull
            let order = value_compare.compare_values(key_val, lv, key_coll)
            if order < 0 { continue }
            if order == 0 and !probe.lower_inclusive { continue }
          }
          if upper_val != null {
            let uv = upper_val ?? value.SqlNull
            let order = value_compare.compare_values(key_val, uv, key_coll)
            if order > 0 { break }
            if order == 0 and !probe.upper_inclusive { break }
          }
        }
        if rec.values.len() > 0 {
          match rec.values[rec.values.len() - 1] {
            value.SqlInt(r) => {
              rowids += [r]
              if rowids.len() > cap { return Ok(ProbeResult(rowids: [], overflow: true)) }
            },
            else => {},
          }
        }
      }
    }
    Ok(())
  }
  match attempt {
    Ok(_) => {},
    Err(error) => { return Err(to_db_error(error)) },
  }
  let sorted_rowids = rowids |> sort()
  Ok(ProbeResult(rowids: unique_sorted_ints(sorted_rowids), overflow: false))
}

proc compile_core(ctx: CompileContext, select: ast.Select, core: ast.SelectCore) -> Result[QueryPlan, failure.DbError] {
  let limits_parameters = ctx.limits.parameters
  let parameter_count = if limits_parameters > ctx.parameters.len() { limits_parameters } else { ctx.parameters.len() }
  let hidden_base = parameter_count + 1
  let prepared = window_support.prepare_select(core.windows, core.columns, select.order_by, hidden_base)?
  var source_ast = core.source
  var filter_ast = core.filter
  if source_ast != null {
    if filter_ast != null {
      let outcome = push_where_conjuncts(ctx, source_ast, filter_ast)
      source_ast = outcome.source
      filter_ast = outcome.filter
    }
  }
  let source = compile_source(ctx, 0, source_ast, null)?
  var total_subs = source.subs
  var base = total_subs.len()
  var window_passes: List[window_support.WindowPassPlan] = []
  for definition in prepared.calls {
    let compiled = compile_window_call(ctx, base, source.scope, definition)?
    window_passes += [compiled.pass]
    total_subs = total_subs + compiled.subs
    base = total_subs.len()
  }
  let output = compile_output(ctx, base, source, prepared.columns)?
  let result_exprs = result_exprs_from_output(output.items, source.scope)
  let result_has_collation = output.has_collation
  total_subs = total_subs + output.subs
  base = total_subs.len()
  let alias_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: ctx.outer_scopes, depth: ctx.depth, probe: ctx.probe, view_stack: ctx.view_stack, aliases: merge_alias_values(alias_values(output.aliases, output.items, source.scope, ctx.outer_scopes), ctx.aliases), ctes: ctx.ctes, cte_stack: ctx.cte_stack, recursive_binding: ctx.recursive_binding, temp: ctx.temp)
  var sf_aggregate = core.group_by.len() > 0
  for item in output.items {
    match item.source {
      OutputCompute(expr) => if grouping.expr_has_aggregate(expr) { sf_aggregate = true },
      else => {},
    }
  }
  var output_pass_index = 0
  while output_pass_index < prepared.output_calls {
    if window_support.pass_has_aggregate(window_passes[output_pass_index]) { sf_aggregate = true }
    output_pass_index += 1
  }
  var having_expr: ast.Expr? = null
  if core.having != null {
    if !sf_aggregate {
      return Err(failure.DbError.Sql(message: "HAVING clause on a non-aggregate query"))
    }
    if prepared.calls.len() > 0 {
      let having_alias = find_window_alias(core.having ?? ast.Literal(value.SqlNull), source.scope, output.aliases, output.items, hidden_base)?
      if having_alias != null {
        return Err(failure.DbError.Sql(message: "misuse of aliased window function " + (having_alias ?? "")))
      }
    }
    let substituted = substitute_aliases_expr(core.having ?? ast.Literal(value.SqlNull), source.scope, output.aliases, output.items)?
    let compiled = compile_expr(alias_ctx, base, substituted, [source.scope], true, false)?
    base += compiled.subs.len()
    total_subs = total_subs + compiled.subs
    having_expr = compiled.expr
  }
  var filter_expr: ast.Expr? = null
  if filter_ast != null {
    if prepared.calls.len() > 0 {
      let filter_alias = find_window_alias(filter_ast ?? ast.Literal(value.SqlNull), source.scope, output.aliases, output.items, hidden_base)?
      if filter_alias != null {
        return Err(failure.DbError.Sql(message: "misuse of aliased window function " + (filter_alias ?? "")))
      }
    }
    let substituted = substitute_aliases_expr(filter_ast ?? ast.Literal(value.SqlNull), source.scope, output.aliases, output.items)?
    let compiled = compile_expr(alias_ctx, base, substituted, [source.scope], sf_aggregate, false)?
    base += compiled.subs.len()
    total_subs = total_subs + compiled.subs
    if sf_aggregate {
      let found_name = grouping.first_aggregate_name(compiled.expr)
      if found_name != null {
        let term = found_name ?? ""
        return Err(failure.DbError.Sql(message: f"misuse of aggregate: {term}()"))
      }
    }
    filter_expr = compiled.expr
  }
  let source_aggregate = source_plan_first_aggregate(plan_of(source.base))
  if source_aggregate != null {
    let term = source_aggregate ?? ""
    if sf_aggregate {
      return Err(failure.DbError.Sql(message: f"misuse of aggregate: {term}()"))
    }
    return Err(failure.DbError.Sql(message: f"misuse of aggregate function {term}()"))
  }
  let order = compile_order(alias_ctx, base, prepared.order_by, source.scope, output.columns, output.aliases, output.named_outputs, output.items)?
  base += order.subs.len()
  total_subs = total_subs + order.subs
  if !sf_aggregate {
    for key in order.keys {
      match key.source {
        OrderExpression(expr) => {
          let found_name = grouping.first_aggregate_name(expr)
          if found_name != null {
            let term = found_name ?? ""
            return Err(failure.DbError.Sql(message: f"misuse of aggregate: {term}()"))
          }
        },
        else => {},
      }
    }
    var order_pass_index = prepared.output_calls
    while order_pass_index < window_passes.len() {
      let found_name = window_support.pass_first_aggregate(window_passes[order_pass_index])
      if found_name != null {
        let term = found_name ?? ""
        return Err(failure.DbError.Sql(message: f"misuse of aggregate: {term}()"))
      }
      order_pass_index += 1
    }
  }
  var group_keys: List[grouping.GroupKeyPlan] = []
  if core.group_by.len() > 0 {
    var group_has_aggregate = false
    var term_index = 0
    for term in core.group_by {
      let peeled = peel_collates(term)
      let ordinal = ordinal_value(peeled.core)
      if ordinal != null {
        let number = ordinal ?? 0
        if number < 1 or number > output.columns.len() {
          let position = term_index + 1
          let suffix = ordinal_suffix(position)
          let message = f"{position}{suffix} GROUP BY term out of range - should be between 1 and {output.columns.len()}"
          return Err(failure.DbError.Sql(message: message))
        }
        let coll = if peeled.has_collate {
          parse_collation(peeled.collation ?? "")?
        } else {
          output.columns[number - 1].collation
        }
        match output.items[number - 1].source {
          OutputColumn(index) => group_keys += [grouping.GroupKeyPlan(source: grouping.GroupKeyColumn(index), collation: coll)],
          OutputCompute(expr) => {
            let window_index = window_support.first_window_parameter(expr, hidden_base)
            if window_index != null {
              let call_index = window_index ?? 0
              let call_name = if call_index >= 0 and call_index < prepared.calls.len() { prepared.calls[call_index].call.name } else { "window" }
              return Err(failure.DbError.Sql(message: f"misuse of window function {call_name}()"))
            }
            if grouping.expr_has_aggregate(expr) { group_has_aggregate = true }
            group_keys += [grouping.GroupKeyPlan(source: grouping.GroupKeyExpr(expr), collation: coll)]
          },
          OutputGroupKey(_) => {},
        }
      } else {
        if prepared.calls.len() > 0 {
          let group_alias = find_window_alias(term, source.scope, output.aliases, output.items, hidden_base)?
          if group_alias != null {
            return Err(failure.DbError.Sql(message: "misuse of aliased window function " + (group_alias ?? "")))
          }
        }
        let substituted = substitute_aliases_expr(term, source.scope, output.aliases, output.items)?
        let compiled = compile_expr(alias_ctx, base, substituted, [source.scope], true, false)?
        base += compiled.subs.len()
        total_subs = total_subs + compiled.subs
        let full = [source.scope] + ctx.outer_scopes
        let info = expr_collation_info(compiled.expr, full)?
        let coll = if info.has { info.kind } else { value.Binary }
        if grouping.expr_has_aggregate(compiled.expr) { group_has_aggregate = true }
        group_keys += [grouping.GroupKeyPlan(source: grouping.GroupKeyExpr(compiled.expr), collation: coll)]
      }
      term_index += 1
    }
    if group_has_aggregate {
      return Err(failure.DbError.Sql(message: "aggregate functions are not allowed in the GROUP BY clause"))
    }
  }
  let limits = compile_limits(ctx, select)?
  let cap = sort_cap(limits)
  var group_plan: grouping.GroupPlan? = null
  var parameter_base = 0
  var plan_output = output.items
  var plan_order_keys = order.keys
  var plan_having = having_expr
  if sf_aggregate {
    var specs: List[ast.FunctionCall] = []
    for item in output.items {
      match item.source {
        OutputCompute(expr) => specs = grouping.collect_aggregates(expr, specs),
        else => {},
      }
    }
    for key in order.keys {
      match key.source {
        OrderExpression(expr) => specs = grouping.collect_aggregates(expr, specs),
        else => {},
      }
    }
    if having_expr != null {
      specs = grouping.collect_aggregates(having_expr ?? ast.Literal(value.SqlNull), specs)
    }
    var pass_collect_index = 0
    while pass_collect_index < window_passes.len() {
      specs = window_support.collect_pass_aggregates(window_passes[pass_collect_index], specs)
      pass_collect_index += 1
    }
    var aggregate_plans: List[grouping.AggregatePlan] = []
    for call in specs {
      let lower = ascii_fold(call.name)
      let is_minmax = (lower == "min" or lower == "max") and call.args.len() == 1
      let is_max = lower == "max" and is_minmax
      var distinct_collations: List[value.Collation] = []
      if call.distinct and call.args.len() > 0 {
        distinct_collations += [result_collation(call.args[0], [source.scope] + ctx.outer_scopes)?]
      }
      var order_specs: List[grouping.OrderSpec] = []
      if !is_minmax {
        for term in call.order_by {
          let direction = if term.descending { sort.Descending } else { sort.Ascending }
          let nulls = if term.nulls_first != null {
            if term.nulls_first ?? false { sort.NullsFirst } else { sort.NullsLast }
          } else {
            sort.default_nulls(direction)
          }
          let info = expr_collation_info(term.expr, [source.scope] + ctx.outer_scopes)?
          let coll = if info.has { info.kind } else { value.Binary }
          order_specs += [grouping.OrderSpec(expr: term.expr, collation: coll, direction: direction, nulls: nulls)]
        }
      }
      aggregate_plans += [grouping.AggregatePlan(call: call, args: call.args, distinct: call.distinct, distinct_collations: distinct_collations, filter: call.filter, order_by: order_specs, is_minmax: is_minmax, is_max: is_max)]
    }
    parameter_base = hidden_base + window_passes.len()
    var key_override: List[Int] = []
    var output_converted: List[Bool] = []
    for _ in output.items {
      key_override += [-1]
      output_converted += [false]
    }
    var key_position = 0
    while key_position < group_keys.len() {
      match group_keys[key_position].source {
        grouping.GroupKeyExpr(key_expr) => {
          var matched_output = -1
          var output_position = 0
          while output_position < output.items.len() {
            match output.items[output_position].source {
              OutputCompute(out_expr) => if grouping.expr_equal(key_expr, out_expr) { matched_output = output_position },
              else => {},
            }
            output_position += 1
          }
          if matched_output >= 0 {
            match output.items[matched_output].source {
              OutputCompute(out_expr) => {
                let peeled_output = peel_collates(out_expr)
                let skip_conversion = match peeled_output.core {
                  ast.Column(_) => true,
                  else => false,
                }
                if !skip_conversion and !output_converted[matched_output] {
                  key_override = key_override[..matched_output] + [key_position] + key_override[matched_output + 1..]
                  output_converted = output_converted[..matched_output] + [true] + output_converted[matched_output + 1..]
                }
              },
              else => {},
            }
          }
        },
        else => {},
      }
      key_position += 1
    }
    var rewritten_items: List[OutputItem] = []
    var output_position = 0
    while output_position < output.items.len() {
      let override = key_override[output_position]
      if override >= 0 {
        rewritten_items += [OutputItem(source: OutputGroupKey(override))]
      } else {
        match output.items[output_position].source {
          OutputColumn(index) => rewritten_items += [OutputItem(source: OutputColumn(index))],
          OutputCompute(expr) => rewritten_items += [OutputItem(source: OutputCompute(grouping.rewrite_aggregates(expr, specs, parameter_base)))],
          OutputGroupKey(index) => rewritten_items += [OutputItem(source: OutputGroupKey(index))],
        }
      }
      output_position += 1
    }
    plan_output = rewritten_items
    var rewritten_keys: List[OrderKeyPlan] = []
    for key in order.keys {
      match key.source {
        OrderOutput(index) => rewritten_keys += [OrderKeyPlan(source: OrderOutput(index), collation: key.collation, direction: key.direction, nulls: key.nulls)],
        OrderExpression(expr) => rewritten_keys += [OrderKeyPlan(source: OrderExpression(grouping.rewrite_aggregates(expr, specs, parameter_base)), collation: key.collation, direction: key.direction, nulls: key.nulls)],
      }
    }
    plan_order_keys = rewritten_keys
    if having_expr != null {
      plan_having = grouping.rewrite_aggregates(having_expr ?? ast.Literal(value.SqlNull), specs, parameter_base)
    }
    var rewritten_passes: List[window_support.WindowPassPlan] = []
    for pass in window_passes {
      rewritten_passes += [window_support.rewrite_pass_aggregates(pass, specs, parameter_base)]
    }
    window_passes = rewritten_passes
    group_plan = grouping.GroupPlan(keys: group_keys, aggregates: aggregate_plans)
  }
  var source_direction = tree.Forward
  var drop_order = false
  if group_plan == null and window_passes.len() == 0 and !core.distinct {
    match source.base {
      BaseTable(info) => {
        if !info.table.body.without_rowid and info.table.root_page != 0 and plan_order_keys.len() > 0 {
          let first_key = plan_order_keys[0]
          var rowid_key = false
          match first_key.source {
            OrderOutput(index) => {
              if index >= 0 and index < plan_output.len() {
                match plan_output[index].source {
                  OutputColumn(position) => {
                    if position >= 0 and position < source.scope.columns.len() {
                      let column = source.scope.columns[position]
                      if column.rowid { rowid_key = true }
                      if info.table.rowid_alias != null and position == (info.table.rowid_alias ?? -1) { rowid_key = true }
                    }
                  },
                  OutputCompute(expr) => {
                    match expr {
                      ast.Column(reference) => {
                        match resolve_column_ref(reference, [source.scope]) {
                          Ok(found) => match found {
                            ColumnFound(depth, position, is_rowid) => {
                              if depth == 0 and position >= 0 and position < source.scope.columns.len() {
                                let column = source.scope.columns[position]
                                if column.rowid or is_rowid { rowid_key = true }
                                if info.table.rowid_alias != null and position == (info.table.rowid_alias ?? -1) { rowid_key = true }
                              }
                            },
                            else => {},
                          },
                          Err(_) => {},
                        }
                      },
                      else => {},
                    }
                  },
                  else => {},
                }
              }
            },
            OrderExpression(expr) => {
              match expr {
                ast.Column(reference) => {
                  match resolve_column_ref(reference, [source.scope]) {
                    Ok(found) => match found {
                      ColumnFound(depth, position, is_rowid) => {
                        if depth == 0 and position >= 0 and position < source.scope.columns.len() {
                          let column = source.scope.columns[position]
                          if column.rowid or is_rowid { rowid_key = true }
                          if info.table.rowid_alias != null and position == (info.table.rowid_alias ?? -1) { rowid_key = true }
                        }
                      },
                      else => {},
                    },
                    Err(_) => {},
                  }
                },
                else => {},
              }
            },
          }
          if rowid_key and first_key.collation == value.Binary {
            drop_order = true
            match first_key.direction {
              sort.Ascending => { source_direction = tree.Forward },
              sort.Descending => { source_direction = tree.Backward },
            }
          }
        }
      },
      else => {},
    }
  }
  let plan_base = match source.base {
    BaseJoin(info) => BaseJoin(push_leaf_join_filters(ctx, info)),
    other => other,
  }
  let source_plan = match plan_base {
    BaseNone => PlanNone,
    BaseTable(info) => {
      var found_seek: Int? = null
      if filter_expr != null {
        found_seek = seek_from_filter(filter_expr ?? ast.Literal(value.SqlNull), info.table, source.scope, ctx.parameters)
      }
      var probe: IndexProbePlan? = null
      if filter_expr != null and found_seek == null and !info.table.body.without_rowid {
        probe = choose_index_probe(ctx, info.table, filter_expr ?? ast.Literal(value.SqlNull), source.scope)
      }
      PlanTable(TableSourcePlan(table: info.table, seek_rowid: found_seek, probe: probe, direction: source_direction, start_rowid: null, end_rowid: null, filters: []))
    },
    BaseSystem => PlanSystem,
    BaseSystemTemp => PlanSystemTemp,
    BaseView(info) => PlanView(info.inner),
    BaseSubquery(info) => PlanSubquery(info),
    BaseFunction(info) => PlanFunction(info),
    BaseJoin(info) => PlanJoin(info),
    BaseWorking => PlanWorking,
    BaseCteRecursion(info) => PlanCteRecursion(info),
  }
  var fts_plan: FtsQuery? = null
  match source.base {
    BaseTable(info) => if info.table.root_page == 0 and !ctx.probe {
      let opened = fts_read.open(ctx.snapshot, info.table.name, ctx.limits)?
      var searches: List[FtsCachedSearch] = []
      if filter_expr != null {
        searches = collect_fts_searches(opened, info.table.name, filter_expr ?? ast.Literal(value.SqlNull), searches, ctx.limits)?
      }
      let source_name = source.source_name ?? info.table.name
      fts_plan = FtsQuery(binding: FtsBinding(source: source_name, table: info.table.name), index: opened, searches: searches)
    },
    else => {},
  }
  var plan_sort_keys = order.sort_keys
  if drop_order {
    plan_order_keys = []
    plan_sort_keys = []
  }
  Ok(QueryPlan(
    columns: output.columns,
    output: plan_output,
    source: source_plan,
    source_scope: source.scope,
    source_env: make_env_split(source.scope),
    values_rows: null,
    filter: filter_expr,
    having: plan_having,
    group: group_plan,
    parameter_base: parameter_base,
    window_base: hidden_base,
    windows: window_passes,
    distinct: core.distinct,
    order_keys: plan_order_keys,
    sort_keys: plan_sort_keys,
    sort_limit: cap,
    limit: limits.limit,
    offset: limits.offset,
    parameters: ctx.parameters,
    facts: ctx.facts,
    limits: ctx.limits,
    max_payload: ctx.max_payload,
    snapshot: ctx.snapshot,
    temp_snapshot: ctx.temp.snapshot,
    subqueries: total_subs,
    result_exprs: result_exprs,
    result_has_collation: result_has_collation,
    compound_members: null,
    fts: fts_plan,
    dropped_order: drop_order,
  ))
}

type CompoundShape = {bodies: List[ast.SelectBody], ops: List[ast.CompoundOp]}

pure flatten_compound_body(body: ast.SelectBody) -> CompoundShape {
  match body {
    ast.Compound(op, left, right) => {
      let left_shape = flatten_compound_body(left)
      let right_shape = flatten_compound_body(right)
      CompoundShape(bodies: left_shape.bodies + right_shape.bodies, ops: left_shape.ops + [op] + right_shape.ops)
    },
    else => CompoundShape(bodies: [body], ops: []),
  }
}

pure canonical_column(reference: ast.ColumnRef, scope: relation.Scope) -> ast.Expr? {
  match resolve_column_ref(reference, [scope]) {
    Ok(found) => match found {
      ColumnFound(depth, position, _) => {
        let marker = ast.ColumnRef(schema: null, table: "@scope", name: f"{depth}:{position}", double_quoted: false)
        let out: ast.Expr? = ast.Column(marker)
        out
      },
      else => null,
    },
    Err(_) => null,
  }
}

pure canonical_expr_list(items: List[ast.Expr], scope: relation.Scope) -> List[ast.Expr]? {
  var out: List[ast.Expr] = []
  for item in items {
    let canonical = canonical_expr(item, scope)
    if canonical == null { return null }
    out += [canonical ?? ast.Literal(value.SqlNull)]
  }
  let result: List[ast.Expr]? = out
  result
}

pure canonical_order_terms(terms: List[ast.OrderTerm], scope: relation.Scope) -> List[ast.OrderTerm]? {
  var out: List[ast.OrderTerm] = []
  for term in terms {
    let canonical = canonical_expr(term.expr, scope)
    if canonical == null { return null }
    out += [ast.OrderTerm(expr: canonical ?? ast.Literal(value.SqlNull), descending: term.descending, nulls_first: term.nulls_first)]
  }
  let result: List[ast.OrderTerm]? = out
  result
}

pure canonical_function(call: ast.FunctionCall, scope: relation.Scope) -> ast.FunctionCall? {
  if call.over != null { return null }
  let args = canonical_expr_list(call.args, scope)
  if args == null { return null }
  let order_by = canonical_order_terms(call.order_by, scope)
  if order_by == null { return null }
  var filter: ast.Expr? = null
  if call.filter != null {
    let canonical = canonical_expr(call.filter ?? ast.Literal(value.SqlNull), scope)
    if canonical == null { return null }
    filter = canonical ?? ast.Literal(value.SqlNull)
  }
  let out: ast.FunctionCall? = ast.FunctionCall(name: call.name, distinct: call.distinct, star: call.star, args: args ?? [], order_by: order_by ?? [], filter: filter, over: null)
  out
}

pure canonical_expr(expr: ast.Expr, scope: relation.Scope) -> ast.Expr? {
  match expr {
    ast.Literal(_) => {
      let out: ast.Expr? = expr
      out
    },
    ast.Boolean(_) => {
      let out: ast.Expr? = expr
      out
    },
    ast.Parameter(_) => {
      let out: ast.Expr? = expr
      out
    },
    ast.Column(reference) => canonical_column(reference, scope),
    ast.Unary(op, inner) => {
      let canonical = canonical_expr(inner, scope)
      if canonical == null { return null }
      let out: ast.Expr? = ast.Unary(op, canonical ?? ast.Literal(value.SqlNull))
      out
    },
    ast.Binary(op, left, right) => {
      let canonical_left = canonical_expr(left, scope)
      if canonical_left == null { return null }
      let canonical_right = canonical_expr(right, scope)
      if canonical_right == null { return null }
      let out: ast.Expr? = ast.Binary(op, canonical_left ?? ast.Literal(value.SqlNull), canonical_right ?? ast.Literal(value.SqlNull))
      out
    },
    ast.Pattern(test) => {
      let subject = canonical_expr(test.subject, scope)
      if subject == null { return null }
      let pattern = canonical_expr(test.pattern, scope)
      if pattern == null { return null }
      var escape: ast.Expr? = null
      if test.escape != null {
        let canonical = canonical_expr(test.escape ?? ast.Literal(value.SqlNull), scope)
        if canonical == null { return null }
        escape = canonical ?? ast.Literal(value.SqlNull)
      }
      let out: ast.Expr? = ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: subject ?? ast.Literal(value.SqlNull), pattern: pattern ?? ast.Literal(value.SqlNull), escape: escape))
      out
    },
    ast.Between(range) => {
      let subject = canonical_expr(range.subject, scope)
      if subject == null { return null }
      let low = canonical_expr(range.low, scope)
      if low == null { return null }
      let high = canonical_expr(range.high, scope)
      if high == null { return null }
      let out: ast.Expr? = ast.Between(ast.RangeTest(negated: range.negated, subject: subject ?? ast.Literal(value.SqlNull), low: low ?? ast.Literal(value.SqlNull), high: high ?? ast.Literal(value.SqlNull)))
      out
    },
    ast.In(test) => match test.source {
      ast.InList(items) => {
        let subject = canonical_expr(test.subject, scope)
        if subject == null { return null }
        let canonical_items = canonical_expr_list(items, scope)
        if canonical_items == null { return null }
        let out: ast.Expr? = ast.In(ast.InTest(negated: test.negated, subject: subject ?? ast.Literal(value.SqlNull), source: ast.InList(canonical_items ?? [])))
        out
      },
      else => null,
    },
    ast.Collate(inner, _) => canonical_expr(inner, scope),
    ast.Cast(inner, declared) => {
      let canonical = canonical_expr(inner, scope)
      if canonical == null { return null }
      let out: ast.Expr? = ast.Cast(canonical ?? ast.Literal(value.SqlNull), declared)
      out
    },
    ast.Case(node) => {
      var subject: ast.Expr? = null
      if node.subject != null {
        let canonical = canonical_expr(node.subject ?? ast.Literal(value.SqlNull), scope)
        if canonical == null { return null }
        subject = canonical ?? ast.Literal(value.SqlNull)
      }
      var arms: List[ast.CaseArm] = []
      for arm in node.arms {
        let condition = canonical_expr(arm.condition, scope)
        if condition == null { return null }
        let result = canonical_expr(arm.result, scope)
        if result == null { return null }
        arms += [ast.CaseArm(condition: condition ?? ast.Literal(value.SqlNull), result: result ?? ast.Literal(value.SqlNull))]
      }
      var otherwise: ast.Expr? = null
      if node.otherwise != null {
        let canonical = canonical_expr(node.otherwise ?? ast.Literal(value.SqlNull), scope)
        if canonical == null { return null }
        otherwise = canonical ?? ast.Literal(value.SqlNull)
      }
      let out: ast.Expr? = ast.Case(ast.CaseExpr(subject: subject, arms: arms, otherwise: otherwise))
      out
    },
    ast.Function(call) => {
      let canonical = canonical_function(call, scope)
      if canonical == null { return null }
      let out: ast.Expr? = ast.Function(canonical ?? call)
      out
    },
    ast.RowValue(items) => {
      let canonical_items = canonical_expr_list(items, scope)
      if canonical_items == null { return null }
      let out: ast.Expr? = ast.RowValue(canonical_items ?? [])
      out
    },
    ast.Raise(action, payload) => {
      var canonical_payload: ast.Expr? = null
      if payload != null {
        let canonical = canonical_expr(payload ?? ast.Literal(value.SqlNull), scope)
        if canonical == null { return null }
        canonical_payload = canonical ?? ast.Literal(value.SqlNull)
      }
      let out: ast.Expr? = ast.Raise(action, canonical_payload)
      out
    },
    else => null,
  }
}

pure single_row_values(plan: QueryPlan) -> Bool {
  if plan.values_rows == null { return false }
  let rows = plan.values_rows ?? []
  rows.len() == 1
}

pure match_order_against_plan(core: ast.Expr, plan: QueryPlan) -> Int? {
  let simple = simple_output_name(core)
  if simple != null and !single_row_values(plan) {
    let name = simple ?? ""
    var index = 0
    while index < plan.columns.len() {
      if ident_eq(plan.columns[index].name, name) {
        let out: Int? = index
        return out
      }
      index += 1
    }
  }
  let canonical = canonical_expr(core, plan.source_scope)
  if canonical == null { return null }
  let left = canonical ?? ast.Literal(value.SqlNull)
  var position = 0
  while position < plan.result_exprs.len() and position < plan.columns.len() {
    let right_canonical = canonical_expr(plan.result_exprs[position], plan.source_scope)
    if right_canonical != null and grouping.expr_equal(left, right_canonical ?? ast.Literal(value.SqlNull)) {
      let out: Int? = position
      return out
    }
    position += 1
  }
  null
}

pure match_order_core(core: ast.Expr, plans: List[QueryPlan]) -> Int? {
  var index = 0
  while index < plans.len() {
    let found = match_order_against_plan(core, plans[index])
    if found != null { return found }
    index += 1
  }
  null
}

proc compile_compound_order(ctx: CompileContext, plans: List[QueryPlan], columns: List[ColumnMeta], terms: List[ast.OrderTerm]) -> Result[OrderCompiled, failure.DbError] {
  let width = columns.len()
  var matches: List[Int] = []
  var has_collates: List[Bool] = []
  var collate_names: List[Str?] = []
  var directions: List[sort.Direction] = []
  var nulls_orders: List[sort.NullsOrder] = []
  var term_position = 0
  for term in terms {
    let direction = if term.descending { sort.Descending } else { sort.Ascending }
    let nulls = if term.nulls_first != null {
      if term.nulls_first ?? false { sort.NullsFirst } else { sort.NullsLast }
    } else {
      sort.default_nulls(direction)
    }
    let peeled = peel_collates(term.expr)
    let ordinal = ordinal_value(peeled.core)
    var matched = -1
    if ordinal != null {
      let number = ordinal ?? 0
      if number < 1 or number > width {
        let suffix = ordinal_suffix(term_position + 1)
        let message = f"{term_position + 1}{suffix} ORDER BY term out of range - should be between 1 and {width}"
        return Err(failure.DbError.Sql(message: message))
      }
      matched = number - 1
    } else {
      let found = match_order_core(peeled.core, plans)
      if found != null { matched = found ?? -1 }
    }
    matches += [matched]
    has_collates += [peeled.has_collate]
    let collate_opt: Str? = if peeled.has_collate { peeled.collation } else { null }
    collate_names += [collate_opt]
    directions += [direction]
    nulls_orders += [nulls]
    term_position += 1
  }
  var unresolved = -1
  var index = 0
  while index < matches.len() {
    if matches[index] < 0 and unresolved < 0 { unresolved = index }
    index += 1
  }
  if unresolved >= 0 {
    let suffix = ordinal_suffix(unresolved + 1)
    let message = f"{unresolved + 1}{suffix} ORDER BY term does not match any column in the result set"
    return Err(failure.DbError.Sql(message: message))
  }
  var keys: List[OrderKeyPlan] = []
  var sort_keys: List[sort.SortKey] = []
  var last_error: failure.DbError? = null
  var key_index = 0
  while key_index < terms.len() {
    let matched_index = matches[key_index]
    var collation = value.Binary
    if matched_index >= 0 and matched_index < columns.len() {
      collation = columns[matched_index].collation
    }
    if has_collates[key_index] {
      let name = collate_names[key_index] ?? ""
      match parse_collation(name) {
        Ok(kind) => { collation = kind },
        Err(error_value) => { last_error = error_value },
      }
    }
    keys += [OrderKeyPlan(source: OrderOutput(matched_index), collation: collation, direction: directions[key_index], nulls: nulls_orders[key_index])]
    sort_keys += [sort.SortKey(column: width + key_index, collation: collation, direction: directions[key_index], nulls: nulls_orders[key_index])]
    key_index += 1
  }
  if last_error != null {
    return Err(last_error ?? failure.DbError.Sql(message: "invalid collation"))
  }
  Ok(OrderCompiled(keys: keys, sort_keys: sort_keys, subs: []))
}

pure compound_op_sql(op: ast.CompoundOp) -> Str {
  match op {
    ast.UnionDistinct => "UNION",
    ast.UnionAll => "UNION ALL",
    ast.Intersect => "INTERSECT",
    ast.Except => "EXCEPT",
  }
}

proc compile_compound_term(ctx: CompileContext, body: ast.SelectBody) -> Result[QueryPlan, failure.DbError] {
  let empty = ast.Select(with_clause: null, body: body, order_by: [], limit: null, offset: null)
  match body {
    ast.Core(core) => compile_core(ctx, empty, core),
    ast.Values(rows) => compile_values(ctx, empty, rows),
    ast.Compound(_, _, _) => Err(failure.DbError.Mismatch(message: "compound term was not flattened")),
  }
}

proc compile_compound(ctx: CompileContext, select: ast.Select, op: ast.CompoundOp, left: ast.SelectBody, right: ast.SelectBody) -> Result[QueryPlan, failure.DbError] {
  let shape = flatten_compound_body(ast.Compound(op, left, right))
  if shape.bodies.len() > ctx.limits.compound_terms {
    return Err(failure.DbError.ResourceLimit(limit: "compound_terms", message: "too many terms in compound SELECT"))
  }
  let limits = compile_limits(ctx, select)?
  var reverse_plans: List[QueryPlan] = []
  var offset = shape.bodies.len()
  while offset > 0 {
    offset -= 1
    let plan = compile_compound_term(ctx, shape.bodies[offset])?
    reverse_plans += [plan]
  }
  var term_plans: List[QueryPlan] = []
  var reversed = reverse_plans.len()
  while reversed > 0 {
    reversed -= 1
    term_plans += [reverse_plans[reversed]]
  }
  if term_plans.len() == 0 {
    return Err(failure.DbError.Mismatch(message: "compound has no terms"))
  }
  let width = term_plans[0].columns.len()
  var term_index = 1
  while term_index < term_plans.len() {
    if term_plans[term_index].columns.len() != width {
      if term_plans[term_index].values_rows != null {
        return Err(failure.DbError.Sql(message: "all VALUES must have the same number of terms"))
      }
      let op_index = term_index - 1
      let op_name = if op_index < shape.ops.len() { compound_op_sql(shape.ops[op_index]) } else { compound_op_sql(op) }
      let message = "SELECTs to the left and right of " + op_name + " do not have the same number of result columns"
      return Err(failure.DbError.Sql(message: message))
    }
    term_index += 1
  }
  var columns: List[ColumnMeta] = []
  var merged_has: List[Bool] = []
  var col = 0
  while col < width {
    let base = term_plans[0].columns[col]
    var collation = value.Binary
    var found = false
    var term_lookup = 0
    while term_lookup < term_plans.len() and !found {
      let candidate = term_plans[term_lookup]
      if col < candidate.result_has_collation.len() and candidate.result_has_collation[col] and col < candidate.columns.len() {
        collation = candidate.columns[col].collation
        found = true
      }
      term_lookup += 1
    }
    columns += [ColumnMeta(name: base.name, affinity: base.affinity, collation: collation)]
    merged_has += [found]
    col += 1
  }
  let order = compile_compound_order(ctx, term_plans, columns, select.order_by)?
  let cap = sort_cap(limits)
  var members: List[CompoundMember] = [CompoundRoot(term_plans[0])]
  var member_index = 1
  while member_index < term_plans.len() {
    let member_op = if member_index - 1 < shape.ops.len() { shape.ops[member_index - 1] } else { op }
    members += [CompoundNext(member_op, term_plans[member_index])]
    member_index += 1
  }
  Ok(QueryPlan(
    columns: columns,
    output: [],
    source: PlanNone,
    source_scope: empty_scope(),
    source_env: make_env_split(empty_scope()),
    values_rows: null,
    filter: null,
    having: null,
    group: null,
    parameter_base: 0,
    window_base: 0,
    windows: [],
    distinct: false,
    order_keys: order.keys,
    sort_keys: order.sort_keys,
    sort_limit: cap,
    limit: limits.limit,
    offset: limits.offset,
    parameters: ctx.parameters,
    facts: ctx.facts,
    limits: ctx.limits,
    max_payload: ctx.max_payload,
    snapshot: ctx.snapshot,
    temp_snapshot: ctx.temp.snapshot,
    subqueries: [],
    result_exprs: term_plans[0].result_exprs,
    result_has_collation: merged_has,
    compound_members: members,
    fts: null,
    dropped_order: false,
  ))
}

proc compile_select_with(ctx: CompileContext, select: ast.Select) -> Result[QueryPlan, failure.DbError] {
  let normalized = grouping.strip_select_scalar_distinct(select)
  var body_ctx = ctx
  if normalized.with_clause != null {
    let clause = normalized.with_clause ?? ast.WithClause(recursive: false, tables: [])
    cte.check_duplicate_names(clause.tables)?
    let scope = cte.CteScope(tables: clause.tables, recursive: clause.recursive, outer: ctx.ctes, outer_scopes: ctx.outer_scopes, depth: ctx.depth)
    body_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: ctx.outer_scopes, depth: ctx.depth, probe: ctx.probe, view_stack: ctx.view_stack, aliases: ctx.aliases, ctes: cte.CteScopePresent(scope), cte_stack: ctx.cte_stack, recursive_binding: ctx.recursive_binding, temp: ctx.temp)
  }
  match normalized.body {
    ast.Core(core) => compile_core(body_ctx, normalized, core),
    ast.Values(rows) => compile_values(body_ctx, normalized, rows),
    ast.Compound(op, left, right) => compile_compound(body_ctx, normalized, op, left, right),
  }
}

pure negate_default(item: value.Value) -> Result[value.Value, failure.DbError] {
  match item {
    value.SqlNull => Ok(value.SqlNull),
    value.SqlInt(integer) => {
      if integer == -9223372036854775807 - 1 {
        Ok(value.SqlReal(integer.float()))
      } else {
        Ok(value.SqlInt(-integer))
      }
    },
    value.SqlReal(real_value) => Ok(value.SqlReal(-real_value)),
    else => Err(failure.DbError.Unsupported(feature: "default expression", message: "unary default operand is not numeric")),
  }
}

pure eval_default(expr: ast.Expr) -> Result[value.Value, failure.DbError] {
  match expr {
    ast.Literal(item) => Ok(item),
    ast.Boolean(flag) => Ok(if flag { value.SqlInt(1) } else { value.SqlInt(0) }),
    ast.Unary(op, inner) => match op {
      ast.Negate => negate_default(eval_default(inner)?),
      ast.Identity => eval_default(inner),
      else => Err(failure.DbError.Unsupported(feature: "default expression", message: "non-literal column default is not supported")),
    },
    ast.Cast(inner, type_name) => {
      let item = eval_default(inner)?
      affinity.cast_value(item, bytes.from_text(type_name))
    },
    ast.Collate(inner, _) => eval_default(inner),
    else => Err(failure.DbError.Unsupported(feature: "default expression", message: "non-literal column default is not supported")),
  }
}

pure column_default(column: schema.Column) -> Result[value.Value, failure.DbError] {
  if column.definition.default_value == null {
    return Ok(affinity.apply_for_storage(column.affinity, value.SqlNull))
  }
  let expr = column.definition.default_value ?? ast.Literal(value.SqlNull)
  let raw = eval_default(expr)?
  Ok(affinity.apply_for_storage(column.affinity, raw))
}

pure convert_stored(kind: value.Affinity, item: value.Value) -> value.Value {
  match kind {
    value.RealAffinity => match item {
      value.SqlInt(integer) => value.SqlReal(integer.float()),
      else => item,
    },
    else => item,
  }
}

pure decode_table_record(data: Bytes, root: Int) -> Result[List[value.Value], failure.DbError] {
  match record_fast.decode(data) {
    Ok(values) => Ok(values),
    Err(failure.DbError.Corrupt {message, ..}) => Err(failure.DbError.Corrupt(page: root, message: message)),
    Err(error) => Err(error),
  }
}

proc map_table_row(table: schema.Table, raw: List[value.Value], rowid: Int?) -> Result[List[value.Value], failure.DbError] {
  var out: List[value.Value] = []
  var index = 0
  while index < table.columns.len() {
    let column = table.columns[index]
    var cell = value.SqlNull
    var is_alias = false
    if table.rowid_alias != null {
      let alias = table.rowid_alias ?? -1
      if alias == index and rowid != null {
        cell = value.SqlInt(rowid ?? 0)
        is_alias = true
      }
    }
    if !is_alias {
      if index < raw.len() {
        cell = convert_stored(column.affinity, raw[index])
      } else {
        cell = column_default(column)?
      }
    }
    out += [cell]
    index += 1
  }
  Ok(out)
}

type RowMap = {alias: Int, width: Int, without_rowid: Bool, real_positions: List[Int], real_flags: List[Bool], all_needed: List[Bool]}

pure all_true_flags(count: Int) -> List[Bool] {
  var out: List[Bool] = []
  var index = 0
  while index < count {
    out += [true]
    index += 1
  }
  out
}

pure make_row_map(table: schema.Table) -> RowMap {
  var real_positions: List[Int] = []
  var real_flags = false_flags(table.columns.len())
  var index = 0
  while index < table.columns.len() {
    if table.columns[index].affinity == value.RealAffinity {
      real_positions += [index]
      real_flags[index] = true
    }
    index += 1
  }
  RowMap(alias: if table.rowid_alias != null { table.rowid_alias ?? -1 } else { -1 }, width: table.columns.len(), without_rowid: table.body.without_rowid, real_positions: real_positions, real_flags: real_flags, all_needed: all_true_flags(table.columns.len()))
}

pure map_row_fast(rm: RowMap, raw: List[value.Value], rowid: Int, include_rowid: Bool) -> List[value.Value] {
  let width = rm.width
  let alias = rm.alias
  if alias == 0 and width <= raw.len() {
    var out = [value.SqlInt(rowid)] + raw[1..width]
    if rm.real_positions.len() > 0 {
      for pos in rm.real_positions {
        match out[pos] {
          value.SqlInt(integer) => { out = out[..pos] + [value.SqlReal(integer.float())] + out[pos + 1..] },
          else => {},
        }
      }
    }
    if include_rowid and !rm.without_rowid { out = out + [value.SqlInt(rowid)] }
    return out
  }
  var out = raw[..width]
  if alias >= 0 and alias < width {
    let empty_before: List[value.Value] = []
    let empty_after: List[value.Value] = []
    let before = if alias > 0 { raw[..alias] } else { empty_before }
    let after = if alias + 1 < width { raw[alias + 1..width] } else { empty_after }
    out = before + [value.SqlInt(rowid)] + after
  }
  if rm.real_positions.len() > 0 {
    for pos in rm.real_positions {
      match out[pos] {
        value.SqlInt(integer) => { out = out[..pos] + [value.SqlReal(integer.float())] + out[pos + 1..] },
        else => {},
      }
    }
  }
  if include_rowid and !rm.without_rowid { out = out + [value.SqlInt(rowid)] }
  out
}

proc map_source_row(table: schema.Table, raw: List[value.Value], rowid: Int) -> Result[List[value.Value], failure.DbError] {
  let rm = make_row_map(table)
  if raw.len() >= rm.width { return Ok(map_row_fast(rm, raw, rowid, true)) }
  var out: List[value.Value] = []
  var index = 0
  let width = table.columns.len()
  let alias = table.rowid_alias
  while index < width {
    let column = table.columns[index]
    var cell = value.SqlNull
    if alias != null and (alias ?? -1) == index {
      cell = value.SqlInt(rowid)
    } else if index < raw.len() {
      let item = raw[index]
      cell = match column.affinity {
        value.RealAffinity => match item {
          value.SqlInt(integer) => value.SqlReal(integer.float()),
          else => item,
        },
        else => item,
      }
    } else {
      cell = column_default(column)?
    }
    out += [cell]
    index += 1
  }
  if !table.body.without_rowid {
    out += [value.SqlInt(rowid)]
  }
  Ok(out)
}


pure to_db_error(error: Error) -> failure.DbError {
  match error {
    failure.DbError.Sql {message} => failure.DbError.Sql(message: message),
    failure.DbError.Unsupported {feature, message} => failure.DbError.Unsupported(feature: feature, message: message),
    failure.DbError.Constraint {kind, message} => failure.DbError.Constraint(kind: kind, message: message),
    failure.DbError.Mismatch {message} => failure.DbError.Mismatch(message: message),
    failure.DbError.TooBig {message} => failure.DbError.TooBig(message: message),
    failure.DbError.Range {message} => failure.DbError.Range(message: message),
    failure.DbError.Misuse {message} => failure.DbError.Misuse(message: message),
    failure.DbError.Busy {message} => failure.DbError.Busy(message: message),
    failure.DbError.BusyRecovery {message} => failure.DbError.BusyRecovery(message: message),
    failure.DbError.BusySnapshot {message} => failure.DbError.BusySnapshot(message: message),
    failure.DbError.Locked {message} => failure.DbError.Locked(message: message),
    failure.DbError.ReadOnly {message} => failure.DbError.ReadOnly(message: message),
    failure.DbError.Interrupted {message} => failure.DbError.Interrupted(message: message),
    failure.DbError.SchemaChanged {message} => failure.DbError.SchemaChanged(message: message),
    failure.DbError.CantOpen {message} => failure.DbError.CantOpen(message: message),
    failure.DbError.NotADatabase {message} => failure.DbError.NotADatabase(message: message),
    failure.DbError.Corrupt {page, message} => failure.DbError.Corrupt(page: page, message: message),
    failure.DbError.Full {message} => failure.DbError.Full(message: message),
    failure.DbError.Io {operation, message} => failure.DbError.Io(operation: operation, message: message),
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "unclassified stream error"),
  }
}

pure truth_to_value(truth: value.Truth) -> value.Value {
  match truth {
    value.IsTrue => value.SqlInt(1),
    value.IsFalse => value.SqlInt(0),
    value.IsUnknown => value.SqlNull,
  }
}

pure comparison_truth(item: value.Value) -> value.Truth {
  match item {
    value.SqlInt(1) => value.IsTrue,
    value.SqlInt(0) => value.IsFalse,
    else => arithmetic.truth_of(item),
  }
}

pure operand_to_qfield(operand: relation.Operand) -> subquery.QField {
  let name: Str? = if operand.collation != null { subquery.collation_name(operand.collation ?? value.Binary) } else { null }
  subquery.QField(value: operand.value, affinity: operand.affinity, collation: name, explicit: operand.explicit, json: operand.json)
}

pure qfield_operand(field: subquery.QField) -> Result[relation.Operand, failure.DbError] {
  let parsed: value.Collation? = if field.collation != null {
    let kind = parse_collation(field.collation ?? "")?
    let named: value.Collation? = kind
    named
  } else {
    null
  }
  Ok(relation.Operand(value: field.value, affinity: field.affinity, collation: parsed, explicit: field.explicit, json: field.json))
}

pure plain_field(item: value.Value, affinity: value.Affinity) -> subquery.QField {
  subquery.QField(value: item, affinity: affinity, collation: null, explicit: false, json: false)
}

pure single_eval(field: subquery.QField) -> subquery.QEval {
  subquery.QEval(single: true, fields: [field])
}

pure multi_eval(fields: List[subquery.QField]) -> subquery.QEval {
  subquery.QEval(single: false, fields: fields)
}

type SynthState = {columns: List[relation.ScopeColumn], values: List[value.Value], next: Int}
type SynthExpr = {state: SynthState, expr: ast.Expr}
type SynthPair = {state: SynthState, left: ast.Expr, right: ast.Expr}

pure synth_name(index: Int) -> Str {
  f"__xsqlite_synth_{index}__"
}

pure synth_empty() -> SynthState {
  SynthState(columns: [], values: [], next: 0)
}

pure synth_add_field(state: SynthState, field: subquery.QField) -> Result[SynthState, failure.DbError] {
  let name = synth_name(state.next)
  if field.collation == null {
    let column = relation.ScopeColumn(source: null, name: name, affinity: field.affinity, collation: value.Binary, hidden: true, rowid: true)
    Ok(SynthState(columns: state.columns + [column], values: state.values + [field.value], next: state.next + 1))
  } else {
    let parsed = parse_collation(field.collation ?? "")?
    let column = relation.ScopeColumn(source: null, name: name, affinity: field.affinity, collation: parsed, hidden: true, rowid: false)
    Ok(SynthState(columns: state.columns + [column], values: state.values + [field.value], next: state.next + 1))
  }
}

pure synth_field_ref(field: subquery.QField, index: Int) -> ast.Expr {
  let base: ast.Expr = ast.Column(ast.ColumnRef(schema: null, table: null, name: synth_name(index), double_quoted: false))
  if field.explicit and field.collation != null {
    ast.Collate(base, field.collation ?? "")
  } else {
    base
  }
}

proc synth_add_eval(state_in: SynthState, evaluated: subquery.QEval, require_single: Bool) -> Result[SynthExpr, failure.DbError] {
  var state = state_in
  if evaluated.single or (require_single and evaluated.fields.len() == 1) {
    let field = if evaluated.fields.len() > 0 { evaluated.fields[0] } else { plain_field(value.SqlNull, value.NoAffinity) }
    let index = state.next
    state = synth_add_field(state, field)?
    Ok(SynthExpr(state: state, expr: synth_field_ref(field, index)))
  } else {
    var refs: List[ast.Expr] = []
    var index = 0
    while index < evaluated.fields.len() {
      let field = evaluated.fields[index]
      let position = state.next
      state = synth_add_field(state, field)?
      refs += [synth_field_ref(field, position)]
      index += 1
    }
    Ok(SynthExpr(state: state, expr: ast.RowValue(refs)))
  }
}

proc synth_require_single(state_in: SynthState, evaluated: subquery.QEval) -> Result[SynthExpr, failure.DbError] {
  if !evaluated.single {
    return Err(failure.DbError.Sql(message: "row value misused"))
  }
  let field = if evaluated.fields.len() > 0 { evaluated.fields[0] } else { plain_field(value.SqlNull, value.NoAffinity) }
  let index = state_in.next
  let state = synth_add_field(state_in, field)?
  Ok(SynthExpr(state: state, expr: synth_field_ref(field, index)))
}

proc synth_add_pair(left_state: SynthState, left: subquery.QEval, right: subquery.QEval, require_left_single: Bool, require_right_single: Bool) -> Result[SynthPair, failure.DbError] {
  let left_added = if require_left_single { synth_require_single(left_state, left)? } else {
    var state = left_state
    if left.single or left.fields.len() == 1 {
      let field = if left.fields.len() > 0 { left.fields[0] } else { plain_field(value.SqlNull, value.NoAffinity) }
      let index = state.next
      state = synth_add_field(state, field)?
      SynthExpr(state: state, expr: synth_field_ref(field, index))
    } else {
      var refs: List[ast.Expr] = []
      var idx = 0
      while idx < left.fields.len() {
        let field = left.fields[idx]
        let position = state.next
        state = synth_add_field(state, field)?
        refs += [synth_field_ref(field, position)]
        idx += 1
      }
      SynthExpr(state: state, expr: ast.RowValue(refs))
    }
  }
  let right_added = if require_right_single { synth_require_single(left_added.state, right)? } else { synth_add_eval(left_added.state, right, false)? }
  Ok(SynthPair(state: right_added.state, left: left_added.expr, right: right_added.expr))
}

pure synth_env(state: SynthState, base: relation.Env) -> relation.Env {
  let scope = relation.Scope(columns: state.columns)
  relation.Env(scopes: [scope] + base.scopes, rows: [state.values] + base.rows, parameters: base.parameters, facts: base.facts, limits: base.limits)
}

proc delegate_operand(expr: ast.Expr, base: relation.Env, state: SynthState) -> Result[relation.Operand, failure.DbError] {
  rel_expr.evaluate(expr, synth_env(state, base), dispatch_function, no_subquery)
}

proc evaluate_delegated(expr: ast.Expr, base: relation.Env, state: SynthState) -> Result[subquery.QField, failure.DbError] {
  let operand = delegate_operand(expr, base, state)?
  Ok(operand_to_qfield(operand))
}

pure subquery_mode_select(mode: Int) -> ast.Select {
  let cell: ast.Expr = ast.Literal(value.SqlInt(mode))
  let rows: List[List[ast.Expr]] = [[cell]]
  ast.Select(with_clause: null, body: ast.Values(rows), order_by: [], limit: ast.Literal(value.SqlInt(mode)), offset: null)
}

proc invoke_subquery(entry: SubqueryEntry, mode: Int, environment: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  let call_env = SubqueryCallEnv(scopes: environment.scopes, rows: environment.rows, parameters: environment.parameters, facts: environment.facts, limits: environment.limits, subquery_call: SubqueryCall(entry: entry))
  let runner: relation.QueryRunner = run_subquery
  runner(subquery_mode_select(mode), call_env, row_limit)
}

proc subquery_rows(entry: SubqueryEntry, mode: Int, environment: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  match entry.body {
    Precompute(ok, stored_rows, error) => {
      if !ok {
        let stored = error ?? failure.DbError.Mismatch(message: "subquery failed")
        return Err(stored)
      }
      Ok(stored_rows)
    },
    Live(_) => invoke_subquery(entry, mode, environment, row_limit),
    CorrelatedTable(info) => evaluate_correlated_table(info, environment),
  }
}

pure corr_is_null(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true,
    value.SqlReal(real_value) => number.real_is_nan(real_value),
    else => false,
  }
}

pure affinity_conversion_independent(kind: value.Affinity) -> Bool {
  match kind {
    value.TextAffinity => false,
    else => true,
  }
}

pure merge_correlated_entries(left: List[CorrelatedEntry], right: List[CorrelatedEntry], collation: value.Collation) -> List[CorrelatedEntry] {
  var merged: List[CorrelatedEntry] = []
  var i = 0
  var j = 0
  while i < left.len() and j < right.len() {
    if value_compare.compare_values(left[i].value, right[j].value, collation) <= 0 {
      merged += [left[i]]
      i += 1
    } else {
      merged += [right[j]]
      j += 1
    }
  }
  while i < left.len() { merged += [left[i]]; i += 1 }
  while j < right.len() { merged += [right[j]]; j += 1 }
  merged
}

pure sort_correlated_entries(entries: List[CorrelatedEntry], collation: value.Collation) -> List[CorrelatedEntry] {
  if entries.len() <= 1 { return entries }
  let middle = entries.len() / 2
  merge_correlated_entries(sort_correlated_entries(entries[..middle], collation), sort_correlated_entries(entries[middle..], collation), collation)
}

pure build_correlated_sorted(rows: List[List[value.Value]], cond: fast_expr.InnerComparison) -> CorrelatedSorted? {
  match cond.op {
    ast.NotEqual => return null,
    else => {},
  }
  if !affinity_conversion_independent(cond.affinity) { return null }
  var entries: List[CorrelatedEntry] = []
  var index = 0
  while index < rows.len() {
    if cond.column < 0 or cond.column >= rows[index].len() { return null }
    let converted = affinity.comparison_pair(cond.affinity, rows[index][cond.column], rows[index][cond.column]).left
    if !corr_is_null(converted) {
      entries += [CorrelatedEntry(value: converted, row_index: index)]
    }
    index += 1
  }
  let ordered = sort_correlated_entries(entries, cond.collation)
  var values: List[value.Value] = []
  var row_indices: List[Int] = []
  for entry in ordered {
    values += [entry.value]
    row_indices += [entry.row_index]
  }
  let out: CorrelatedSorted? = CorrelatedSorted(values: values, rows: row_indices)
  out
}

pure lower_bound_correlated(values: List[value.Value], key: value.Value, collation: value.Collation) -> Int {
  var low = 0
  var high = values.len()
  while low < high {
    let middle = (low + high) / 2
    if value_compare.compare_values(values[middle], key, collation) < 0 { low = middle + 1 } else { high = middle }
  }
  low
}

pure upper_bound_correlated(values: List[value.Value], key: value.Value, collation: value.Collation) -> Int {
  var low = 0
  var high = values.len()
  while low < high {
    let middle = (low + high) / 2
    if value_compare.compare_values(values[middle], key, collation) <= 0 { low = middle + 1 } else { high = middle }
  }
  low
}

pure correlated_bounds(op: ast.BinaryOp, values: List[value.Value], key: value.Value, collation: value.Collation) -> CorrelatedRange {
  let total = values.len()
  match op {
    ast.Less => {
      let bound = lower_bound_correlated(values, key, collation)
      CorrelatedRange(lo: 0, hi: bound)
    },
    ast.LessEqual => {
      let bound = upper_bound_correlated(values, key, collation)
      CorrelatedRange(lo: 0, hi: bound)
    },
    ast.Greater => {
      let bound = upper_bound_correlated(values, key, collation)
      CorrelatedRange(lo: bound, hi: total)
    },
    ast.GreaterEqual => {
      let bound = lower_bound_correlated(values, key, collation)
      CorrelatedRange(lo: bound, hi: total)
    },
    ast.Equal => {
      let lo = lower_bound_correlated(values, key, collation)
      let hi = upper_bound_correlated(values, key, collation)
      CorrelatedRange(lo: lo, hi: hi)
    },
    else => CorrelatedRange(lo: 0, hi: 0),
  }
}

proc sorted_condition_count(cond: fast_expr.InnerComparison, sorted: CorrelatedSorted, outer_raw: value.Value) -> Int {
  let converted_outer = affinity.comparison_pair(cond.affinity, outer_raw, outer_raw).right
  if corr_is_null(converted_outer) { return 0 }
  match cond.op {
    ast.NotEqual => {
      let lo = lower_bound_correlated(sorted.values, converted_outer, cond.collation)
      let hi = upper_bound_correlated(sorted.values, converted_outer, cond.collation)
      return sorted.values.len() - (hi - lo)
    },
    else => {},
  }
  let bounds = correlated_bounds(cond.op, sorted.values, converted_outer, cond.collation)
  let count = bounds.hi - bounds.lo
  if count < 0 { 0 } else { count }
}

proc correlated_agg_begin(agg: CorrelatedAggregate) -> Result[aggregate.AggregateState, failure.DbError] {
  let started = aggregate.start(agg.name, agg.argc)?
  let state_opt = started
  if state_opt == null {
    return Err(failure.DbError.Mismatch(message: "aggregate lookup returned no state"))
  }
  let state_val = state_opt
  Ok(state_val)
}

proc correlated_agg_step(state: aggregate.AggregateState, agg: CorrelatedAggregate, arg_value: value.Value) -> Result[aggregate.AggregateState, failure.DbError] {
  let operand = relation.Operand(value: arg_value, affinity: agg.affinity, collation: agg.collation, explicit: agg.explicit, json: false)
  aggregate.step(state, [operand])
}

proc correlated_agg_arg(agg: CorrelatedAggregate, row: List[value.Value], outer_arg: value.Value, environment: relation.Env) -> value.Value {
  let col_opt = agg.column
  if col_opt != null {
    let col = col_opt ?? -1
    if col >= 0 and col < row.len() { return row[col] }
    return value.SqlNull
  }
  if agg.outer_only { return outer_arg }
  let eval_rows = [row] + environment.rows
  fast_expr.eval(agg.fast, eval_rows, environment.parameters)
}

proc evaluate_correlated_table(info: CorrelatedTablePlan, environment: relation.Env) -> Result[List[List[value.Value]], failure.DbError] {
  let conds_opt = info.conds
  if conds_opt != null and environment.rows.len() == info.outer_depth and info.inner_env.identity {
    let conds = conds_opt ?? []
    if conds.len() > 0 {
      let dummy: List[value.Value] = []
      let eval_rows = [dummy] + environment.rows
      var outer_values: List[value.Value] = []
      for cond in conds {
        outer_values += [fast_expr.eval(cond.outer, eval_rows, environment.parameters)]
      }
      let agg_opt = info.agg
      if agg_opt != null and environment.rows.len() == info.outer_depth {
        let agg = agg_opt
        var outer_arg = value.SqlNull
        if agg.outer_only {
          outer_arg = fast_expr.eval(agg.fast, eval_rows, environment.parameters)
        }
        var state = correlated_agg_begin(agg)?
        if conds.len() == 1 {
          let cond = conds[0]
          let outer_raw = outer_values[0]
          let sorted_opt = info.sorted0
          if sorted_opt != null {
            let sorted = sorted_opt ?? CorrelatedSorted(values: [], rows: [])
            let converted_outer = affinity.comparison_pair(cond.affinity, outer_raw, outer_raw).right
            if !corr_is_null(converted_outer) {
              let bounds = correlated_bounds(cond.op, sorted.values, converted_outer, cond.collation)
              var position = bounds.lo
              while position < bounds.hi and position < sorted.rows.len() {
                let row = info.rows[sorted.rows[position]]
                let next_state = correlated_agg_step(state, agg, correlated_agg_arg(agg, row, outer_arg, environment))?
                state = next_state
                position += 1
              }
            }
          } else {
            for row in info.rows {
              let value_at = if cond.column >= 0 and cond.column < row.len() { row[cond.column] } else { value.SqlNull }
              if fast_expr.compare_condition(cond.affinity, cond.op, value_at, outer_raw, cond.collation) == value.IsTrue {
                let next_state = correlated_agg_step(state, agg, correlated_agg_arg(agg, row, outer_arg, environment))?
                state = next_state
              }
            }
          }
        } else {
          let sorted_opt = info.sorted0
          if sorted_opt != null {
            let sorted = sorted_opt ?? CorrelatedSorted(values: [], rows: [])
            let first = conds[0]
            let converted_outer = affinity.comparison_pair(first.affinity, outer_values[0], outer_values[0]).right
            if !corr_is_null(converted_outer) {
              let bounds = correlated_bounds(first.op, sorted.values, converted_outer, first.collation)
              var position = bounds.lo
              while position < bounds.hi and position < sorted.rows.len() {
                let row = info.rows[sorted.rows[position]]
                var matched = true
                var cond_index = 1
                while cond_index < conds.len() {
                  let cond = conds[cond_index]
                  let value_at = if cond.column >= 0 and cond.column < row.len() { row[cond.column] } else { value.SqlNull }
                  if fast_expr.compare_condition(cond.affinity, cond.op, value_at, outer_values[cond_index], cond.collation) != value.IsTrue {
                    matched = false
                    break
                  }
                  cond_index += 1
                }
                if matched {
                  let next_state = correlated_agg_step(state, agg, correlated_agg_arg(agg, row, outer_arg, environment))?
                  state = next_state
                }
                position += 1
              }
            }
          } else {
            for row in info.rows {
              var matched = true
              var cond_index = 0
              while cond_index < conds.len() {
                let cond = conds[cond_index]
                let value_at = if cond.column >= 0 and cond.column < row.len() { row[cond.column] } else { value.SqlNull }
                if fast_expr.compare_condition(cond.affinity, cond.op, value_at, outer_values[cond_index], cond.collation) != value.IsTrue {
                  matched = false
                  break
                }
                cond_index += 1
              }
              if matched {
                let next_state = correlated_agg_step(state, agg, correlated_agg_arg(agg, row, outer_arg, environment))?
                state = next_state
              }
            }
          }
        }
        let finished = aggregate.finish(state)?
        var out: List[List[value.Value]] = []
        out += [[finished]]
        return Ok(out)
      }
      var count = 0
      var found = false
      if conds.len() == 1 {
        let cond = conds[0]
        let outer_raw = outer_values[0]
        let sorted_opt = info.sorted0
        if sorted_opt != null {
          let sorted = sorted_opt ?? CorrelatedSorted(values: [], rows: [])
          count = sorted_condition_count(cond, sorted, outer_raw)
          if count > 0 { found = true }
        } else {
          for row in info.rows {
            let value_at = if cond.column >= 0 and cond.column < row.len() { row[cond.column] } else { value.SqlNull }
            let truth = fast_expr.compare_condition(cond.affinity, cond.op, value_at, outer_raw, cond.collation)
            if truth == value.IsTrue {
              if info.want_count { count += 1 } else { found = true; break }
            }
          }
        }
      } else {
        let sorted_opt = info.sorted0
        if sorted_opt != null {
          let sorted = sorted_opt ?? CorrelatedSorted(values: [], rows: [])
          let first = conds[0]
          let converted_outer = affinity.comparison_pair(first.affinity, outer_values[0], outer_values[0]).right
          if !corr_is_null(converted_outer) {
            let bounds = correlated_bounds(first.op, sorted.values, converted_outer, first.collation)
            var position = bounds.lo
            while position < bounds.hi and position < sorted.rows.len() {
              let row = info.rows[sorted.rows[position]]
              var matched = true
              var cond_index = 1
              while cond_index < conds.len() {
                let cond = conds[cond_index]
                let value_at = if cond.column >= 0 and cond.column < row.len() { row[cond.column] } else { value.SqlNull }
                if fast_expr.compare_condition(cond.affinity, cond.op, value_at, outer_values[cond_index], cond.collation) != value.IsTrue {
                  matched = false
                  break
                }
                cond_index += 1
              }
              if matched {
                if info.want_count { count += 1 } else { found = true; break }
              }
              position += 1
            }
          }
        } else {
          for row in info.rows {
            var matched = true
            var cond_index = 0
            while cond_index < conds.len() {
              let cond = conds[cond_index]
              let value_at = if cond.column >= 0 and cond.column < row.len() { row[cond.column] } else { value.SqlNull }
              if fast_expr.compare_condition(cond.affinity, cond.op, value_at, outer_values[cond_index], cond.collation) != value.IsTrue {
                matched = false
                break
              }
              cond_index += 1
            }
            if matched {
              if info.want_count { count += 1 } else { found = true; break }
            }
          }
        }
      }
      if info.want_count {
        var out: List[List[value.Value]] = []
        out += [[value.SqlInt(count)]]
        return Ok(out)
      }
      var out: List[List[value.Value]] = []
      if found { out += [[]] }
      return Ok(out)
    }
  }
  var count = 0
  var found = false
  let agg_fallback = info.agg
  if agg_fallback != null and info.inner_env.identity and environment.rows.len() == info.outer_depth {
    let agg = agg_fallback
    let dummy: List[value.Value] = []
    var outer_arg = value.SqlNull
    if agg.outer_only {
      let eval_outer_rows = [dummy] + environment.rows
      outer_arg = fast_expr.eval(agg.fast, eval_outer_rows, environment.parameters)
    }
    var state = correlated_agg_begin(agg)?
    for row in info.rows {
      let split = env_split_rows(info.inner_env, row)
      let eval_rows = split + environment.rows
      if fast_expr.eval_truth(info.filter, eval_rows, environment.parameters) == value.IsTrue {
        let arg_val = correlated_agg_arg(agg, row, outer_arg, environment)
        let next_state = correlated_agg_step(state, agg, arg_val)?
        state = next_state
      }
    }
    let finished = aggregate.finish(state)?
    var out: List[List[value.Value]] = []
    out += [[finished]]
    return Ok(out)
  }
  for row in info.rows {
    let split = env_split_rows(info.inner_env, row)
    let eval_rows = split + environment.rows
    if fast_expr.eval_truth(info.filter, eval_rows, environment.parameters) == value.IsTrue {
      if info.want_count {
        count += 1
      } else {
        found = true
        break
      }
    }
  }
  if info.want_count {
    var out: List[List[value.Value]] = []
    out += [[value.SqlInt(count)]]
    return Ok(out)
  }
  var out: List[List[value.Value]] = []
  if found { out += [[]] }
  Ok(out)
}

proc run_subquery(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  var mode = 0
  if select.limit != null {
    match select.limit ?? ast.Literal(value.SqlNull) {
      ast.Literal(value.SqlInt(code)) => { mode = code },
      else => {},
    }
  }
  let any_outer: Any = outer
  let parsed = any_outer.require(SubqueryCallEnvelope)
  let call = match parsed {
    Ok(found) => found,
    Err(_) => { return Err(failure.DbError.Mismatch(message: "invalid subquery call context")) },
  }
  match call.subquery_call.entry.body {
    Precompute(ok, stored_rows, error) => {
      if !ok {
        let stored = error ?? failure.DbError.Mismatch(message: "subquery failed")
        return Err(stored)
      }
      Ok(stored_rows)
    },
    Live(plan) => {
      if mode == 0 {
        collect_scalar_rows(plan, outer.scopes, outer.rows)
      } else if mode == 1 {
        let existed = execute_exists_plan(plan, outer.scopes, outer.rows)?
        var rows: List[List[value.Value]] = []
        if existed { rows += [[]] }
        Ok(rows)
      } else if mode == 2 {
        collect_in_rows(plan, outer.scopes, outer.rows, row_limit)
      } else {
        Err(failure.DbError.Mismatch(message: "unknown subquery mode"))
      }
    },
    CorrelatedTable(info) => evaluate_correlated_table(info, outer),
  }
}

proc evaluate_marker_scalar(expr: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  let marker = subquery.scalar_marker(expr)
  if marker == null { return Err(failure.DbError.Mismatch(message: "invalid scalar subquery marker")) }
  let info = marker ?? subquery.ScalarMarker(index: 0, affinity: value.NoAffinity, width: 1)
  let entry = lookup_subquery_entry(runtime.subqueries, info.index)?
  let rows = subquery_rows(entry, 0, environment, 1)?
  let width = entry.columns.len()
  if width == 1 {
    var item = value.SqlNull
    if rows.len() > 0 and rows[0].len() > 0 { item = rows[0][0] }
    let affinity = if entry.columns.len() > 0 { entry.columns[0].affinity } else { value.NoAffinity }
    return Ok(single_eval(subquery.QField(value: item, affinity: affinity, collation: null, explicit: false, json: false)))
  }
  var fields: List[subquery.QField] = []
  var index = 0
  while index < width {
    var item = value.SqlNull
    if rows.len() > 0 and index < rows[0].len() { item = rows[0][index] }
    let affinity = if index < entry.columns.len() { entry.columns[index].affinity } else { value.NoAffinity }
    fields += [subquery.QField(value: item, affinity: affinity, collation: null, explicit: false, json: false)]
    index += 1
  }
  Ok(subquery.QEval(single: false, fields: fields))
}

proc evaluate_marker_exists(expr: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  let index = subquery.exists_marker(expr)
  if index == null { return Err(failure.DbError.Mismatch(message: "invalid exists subquery marker")) }
  let entry = lookup_subquery_entry(runtime.subqueries, index ?? 0)?
  let rows = subquery_rows(entry, 1, environment, 1)?
  let result = if rows.len() > 0 { value.SqlInt(1) } else { value.SqlInt(0) }
  Ok(single_eval(plain_field(result, value.NoAffinity)))
}

proc compare_in_row(subject: subquery.QEval, row: List[value.Value], columns: List[ColumnMeta], base_env: relation.Env) -> Result[value.Truth, failure.DbError] {
  var state = synth_empty()
  let left_added = synth_add_eval(state, subject, false)?
  state = left_added.state
  var right_fields: List[subquery.QField] = []
  var index = 0
  while index < row.len() {
    let affinity = if index < columns.len() { columns[index].affinity } else { value.NoAffinity }
    let collation_name = if index < columns.len() { subquery.collation_name(columns[index].collation) } else { "BINARY" }
    right_fields += [subquery.QField(value: row[index], affinity: affinity, collation: collation_name, explicit: false, json: false)]
    index += 1
  }
  let right_eval = if subject.single {
    if right_fields.len() > 0 { single_eval(right_fields[0]) } else { single_eval(plain_field(value.SqlNull, value.NoAffinity)) }
  } else {
    multi_eval(right_fields)
  }
  let right_added = synth_add_eval(state, right_eval, false)?
  state = right_added.state
  let comparison = ast.Binary(ast.Equal, left_added.expr, right_added.expr)
  let operand = delegate_operand(comparison, base_env, state)?
  Ok(comparison_truth(operand.value))
}

proc evaluate_marker_in(expr: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  let marker = subquery.in_marker(expr)
  if marker == null { return Err(failure.DbError.Mismatch(message: "invalid IN subquery marker")) }
  let info = marker ?? subquery.InMarker(subject: ast.Literal(value.SqlNull), index: 0, negated: false, collation: null)
  let entry = lookup_subquery_entry(runtime.subqueries, info.index)?
  let subject = eval_query_expr(info.subject, environment, runtime)?
  let membership_opt = entry.membership
  if membership_opt != null {
    let membership = membership_opt ?? InMembership(affinity: value.NoAffinity, collation: value.Binary, column_affinity: value.NoAffinity, column_collation: value.Binary, keys: {}, has_null: false, row_count: 0)
    let applies = membership_applies(membership, subject, entry.columns)?
    if applies {
      let left = subject.fields[0]
      var base_truth = value.IsFalse
      let converted = affinity.comparison_pair(membership.affinity, left.value, left.value).left
      if corr_is_null(converted) {
        if membership.row_count > 0 { base_truth = value.IsUnknown }
      } else {
        let key = sort.value_key(converted, membership.collation)
        match membership.keys.get(key) {
          Ok(_) => { base_truth = value.IsTrue },
          Err(_) => { if membership.has_null { base_truth = value.IsUnknown } },
        }
      }
      let final_truth = if info.negated { arithmetic.not_truth(base_truth) } else { base_truth }
      return Ok(single_eval(subquery.QField(value: truth_to_value(final_truth), affinity: value.NoAffinity, collation: info.collation, explicit: info.collation != null, json: false)))
    }
  }
  let rows = subquery_rows(entry, 2, environment, runtime.limits.sort_rows)?
  let expected = if subject.single { 1 } else { subject.fields.len() }
  var index = 0
  while index < rows.len() {
    if rows[index].len() != expected {
      return Err(failure.DbError.Sql(message: f"sub-select returns {rows[index].len()} columns - expected {expected}"))
    }
    index += 1
  }
  var matched = false
  var saw_unknown = false
  if subject.single and entry.columns.len() == 1 {
    let left = subject.fields[0]
    let right_name = subquery.collation_name(entry.columns[0].collation)
    let affinity_kind = compare_pair_affinity(left.affinity, entry.columns[0].affinity)
    let collation_kind = in_effective_collation(left.collation, left.explicit, right_name)?
    index = 0
    while index < rows.len() {
      let field_truth = value_compare.compare_truth_with_affinity(affinity_kind, value_compare.Equal, left.value, rows[index][0], collation_kind)
      if field_truth == value.IsTrue {
        matched = true
        break
      }
      if field_truth == value.IsUnknown { saw_unknown = true }
      index += 1
    }
  } else {
    index = 0
    while index < rows.len() {
      let truth = compare_in_row(subject, rows[index], entry.columns, environment)?
      if truth == value.IsTrue {
        matched = true
        break
      }
      if truth == value.IsUnknown { saw_unknown = true }
      index += 1
    }
  }
  var base_truth = value.IsFalse
  if matched { base_truth = value.IsTrue } else if saw_unknown { base_truth = value.IsUnknown }
  let final_truth = if info.negated { arithmetic.not_truth(base_truth) } else { base_truth }
  Ok(single_eval(subquery.QField(value: truth_to_value(final_truth), affinity: value.NoAffinity, collation: info.collation, explicit: info.collation != null, json: false)))
}

pure logical_literal_leaf(expr: ast.Expr) -> Bool {
  match expr {
    ast.Unary(ast.Negate, inner) => logical_literal_leaf(inner),
    ast.Unary(ast.Identity, inner) => logical_literal_leaf(inner),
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

pure logical_always_truth(expr: ast.Expr) -> Int? {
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
    ast.Unary(ast.IsNullTest, inner) => if logical_literal_leaf(inner) { 0 } else { null },
    ast.Unary(ast.NotNullTest, inner) => if logical_literal_leaf(inner) { 1 } else { null },
    ast.Binary(ast.Is, left, right) => match right {
      ast.Literal(value.SqlNull) => if logical_literal_leaf(left) { 0 } else { null },
      else => null,
    },
    ast.Binary(ast.IsNot, left, right) => match right {
      ast.Literal(value.SqlNull) => if logical_literal_leaf(left) { 1 } else { null },
      else => null,
    },
    else => null,
  }
}

pure logical_simplify_pair(is_and: Bool, left: ast.Expr, right: ast.Expr) -> ast.Expr {
  let left_truth = logical_always_truth(left)
  let right_truth = logical_always_truth(right)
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

pure logical_simplify(expr: ast.Expr) -> ast.Expr {
  match expr {
    ast.Binary(op, left, right) => match op {
      ast.LogicalAnd => logical_simplify_pair(true, logical_simplify(left), logical_simplify(right)),
      ast.LogicalOr => logical_simplify_pair(false, logical_simplify(left), logical_simplify(right)),
      else => expr,
    },
    else => expr,
  }
}

proc evaluate_logical_expr(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  let is_and = match op { ast.LogicalAnd => true, else => false }
  let original = ast.Binary(op, left, right)
  let meta = subquery.syntactic_collation(original)
  let simplified = logical_simplify(original)
  match simplified {
    ast.Binary(op2, left2, right2) => {
      let is_and2 = match op2 { ast.LogicalAnd => true, else => false }
      let left_has = subquery.contains_marker(left2)
      let right_has = subquery.contains_marker(right2)
      var left_truth = value.IsUnknown
      var right_truth = value.IsUnknown
      var left_value = value.SqlNull
      var right_value = value.SqlNull
      if left_has and !right_has {
        let right_eval = eval_query_expr(right2, environment, runtime)?
        let right_item = synth_require_single(synth_empty(), right_eval)?
        right_truth = arithmetic.truth_of(right_item.state.values[0])
        if is_and2 and right_truth == value.IsFalse {
          return Ok(single_eval(subquery.QField(value: value.SqlInt(0), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
        }
        if !is_and2 and right_truth == value.IsTrue {
          return Ok(single_eval(subquery.QField(value: value.SqlInt(1), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
        }
        let left_eval = eval_query_expr(left2, environment, runtime)?
        let left_item = synth_require_single(synth_empty(), left_eval)?
        left_truth = arithmetic.truth_of(left_item.state.values[0])
      } else {
        let left_eval = eval_query_expr(left2, environment, runtime)?
        let left_item = synth_require_single(synth_empty(), left_eval)?
        left_value = left_item.state.values[0]
        left_truth = arithmetic.truth_of(left_value)
        if is_and2 and left_truth == value.IsFalse {
          return Ok(single_eval(subquery.QField(value: value.SqlInt(0), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
        }
        if !is_and2 and left_truth == value.IsTrue {
          return Ok(single_eval(subquery.QField(value: value.SqlInt(1), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
        }
        let right_eval = eval_query_expr(right2, environment, runtime)?
        let right_item = synth_require_single(synth_empty(), right_eval)?
        right_value = right_item.state.values[0]
        right_truth = arithmetic.truth_of(right_value)
        let _ = right_value
      }
      let combined = if is_and2 { arithmetic.and_truth(left_truth, right_truth) } else { arithmetic.or_truth(left_truth, right_truth) }
      return Ok(single_eval(subquery.QField(value: truth_to_value(combined), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
    },
    else => {
      let evaluated = eval_query_expr(simplified, environment, runtime)?
      let item = synth_require_single(synth_empty(), evaluated)?
      let raw = item.state.values[0]
      let truth = arithmetic.truth_of(raw)
      return Ok(single_eval(subquery.QField(value: truth_to_value(truth), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
    },
  }
}

proc eval_binary_q(op: ast.BinaryOp, left: ast.Expr, right: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  match op {
    ast.LogicalAnd => return evaluate_logical_expr(op, left, right, environment, runtime),
    ast.LogicalOr => return evaluate_logical_expr(op, left, right, environment, runtime),
    else => {},
  }
  if op == ast.Is or op == ast.IsNot {
    let truth_flag = subquery.truth_literal(right)
    if truth_flag != null {
      let left_eval = eval_query_expr(left, environment, runtime)?
      let left_item = synth_require_single(synth_empty(), left_eval)?
      let left_field = left_eval.fields[0]
      let expected_true = truth_flag ?? false
      let left_truth = arithmetic.truth_of(left_field.value)
      let matched = if expected_true { left_truth == value.IsTrue } else { left_truth == value.IsFalse }
      let answer = if op == ast.IsNot { !matched } else { matched }
      let meta: Str? = if left_field.explicit { left_field.collation } else { null }
      let result = if answer { value.SqlInt(1) } else { value.SqlInt(0) }
      return Ok(single_eval(subquery.QField(value: result, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
    }
  }
  let left_eval = eval_query_expr(left, environment, runtime)?
  let right_eval = eval_query_expr(right, environment, runtime)?
  let pair = synth_add_pair(synth_empty(), left_eval, right_eval, false, false)?
  let field = evaluate_delegated(ast.Binary(op, pair.left, pair.right), environment, pair.state)?
  Ok(single_eval(field))
}

proc eval_pattern_q(test: ast.PatternTest, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  var state = synth_empty()
  let pattern_eval = eval_query_expr(test.pattern, environment, runtime)?
  let pattern_added = synth_require_single(state, pattern_eval)?
  state = pattern_added.state
  let subject_eval = eval_query_expr(test.subject, environment, runtime)?
  let subject_added = synth_require_single(state, subject_eval)?
  state = subject_added.state
  var escape_expr: ast.Expr? = null
  if test.escape != null {
    let escape_eval = eval_query_expr(test.escape ?? ast.Literal(value.SqlNull), environment, runtime)?
    let escape_added = synth_require_single(state, escape_eval)?
    state = escape_added.state
    escape_expr = escape_added.expr
  }
  let rebuilt = ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: subject_added.expr, pattern: pattern_added.expr, escape: escape_expr))
  let field = evaluate_delegated(rebuilt, environment, state)?
  Ok(single_eval(field))
}

proc eval_between_q(range: ast.RangeTest, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  let subject_eval = eval_query_expr(range.subject, environment, runtime)?
  let low_eval = eval_query_expr(range.low, environment, runtime)?
  let high_eval = eval_query_expr(range.high, environment, runtime)?
  var state = synth_empty()
  let subject_added = synth_add_eval(state, subject_eval, false)?
  state = subject_added.state
  let low_added = synth_add_eval(state, low_eval, false)?
  state = low_added.state
  let high_added = synth_add_eval(state, high_eval, false)?
  state = high_added.state
  let rebuilt = ast.Between(ast.RangeTest(negated: range.negated, subject: subject_added.expr, low: low_added.expr, high: high_added.expr))
  let field = evaluate_delegated(rebuilt, environment, state)?
  Ok(single_eval(field))
}

proc eval_in_list_q(test: ast.InTest, items: List[ast.Expr], original: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  let meta = subquery.syntactic_collation(original)
  if items.len() == 0 {
    let result = if test.negated { value.SqlInt(1) } else { value.SqlInt(0) }
    return Ok(single_eval(subquery.QField(value: result, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
  }
  let subject_eval = eval_query_expr(test.subject, environment, runtime)?
  var matched = false
  var saw_unknown = false
  var index = 0
  while index < items.len() {
    let item_eval = eval_query_expr(items[index], environment, runtime)?
    var state = synth_empty()
    let subject_added = synth_add_eval(state, subject_eval, false)?
    state = subject_added.state
    let item_added = synth_add_eval(state, item_eval, false)?
    state = item_added.state
    let rebuilt = ast.In(ast.InTest(negated: false, subject: subject_added.expr, source: ast.InList([item_added.expr])))
    let operand = delegate_operand(rebuilt, environment, state)?
    let truth = comparison_truth(operand.value)
    if truth == value.IsTrue {
      matched = true
      break
    }
    if truth == value.IsUnknown { saw_unknown = true }
    index += 1
  }
  var base_truth = value.IsFalse
  if matched { base_truth = value.IsTrue } else if saw_unknown { base_truth = value.IsUnknown }
  let final_truth = if test.negated { arithmetic.not_truth(base_truth) } else { base_truth }
  Ok(single_eval(subquery.QField(value: truth_to_value(final_truth), affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
}

proc eval_case_q(node: ast.CaseExpr, original: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  let meta = subquery.syntactic_collation(original)
  var subject_eval = single_eval(plain_field(value.SqlNull, value.NoAffinity))
  var has_subject = false
  if node.subject != null {
    subject_eval = eval_query_expr(node.subject ?? ast.Literal(value.SqlNull), environment, runtime)?
    has_subject = true
  }
  var arm_index = 0
  while arm_index < node.arms.len() {
    let arm = node.arms[arm_index]
    let condition_eval = eval_query_expr(arm.condition, environment, runtime)?
    var matched = false
    if has_subject {
      let pair = synth_add_pair(synth_empty(), subject_eval, condition_eval, false, false)?
      let comparison = ast.Binary(ast.Equal, pair.left, pair.right)
      let operand = delegate_operand(comparison, environment, pair.state)?
      matched = comparison_truth(operand.value) == value.IsTrue
    } else {
      let item = synth_require_single(synth_empty(), condition_eval)?
      matched = arithmetic.truth_of(item.state.values[0]) == value.IsTrue
    }
    if matched {
      let chosen = eval_query_expr(arm.result, environment, runtime)?
      let chosen_item = synth_require_single(synth_empty(), chosen)?
      let value_in = chosen_item.state.values[0]
      return Ok(single_eval(subquery.QField(value: value_in, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
    }
    arm_index += 1
  }
  if node.otherwise != null {
    let chosen = eval_query_expr(node.otherwise ?? ast.Literal(value.SqlNull), environment, runtime)?
    let chosen_item = synth_require_single(synth_empty(), chosen)?
    let value_in = chosen_item.state.values[0]
    return Ok(single_eval(subquery.QField(value: value_in, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
  }
  Ok(single_eval(subquery.QField(value: value.SqlNull, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
}

proc eval_lazy_function_q(lowered: Str, call: ast.FunctionCall, meta: Str?, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  if lowered == "coalesce" {
    if call.args.len() < 2 {
      return Err(failure.DbError.Sql(message: "wrong number of arguments to function " + call.name + "()"))
    }
    var index = 0
    while index < call.args.len() {
      let item = eval_query_expr(call.args[index], environment, runtime)?
      let single = synth_require_single(synth_empty(), item)?
      let value_in = single.state.values[0]
      let is_null = match value_in {
        value.SqlNull => true,
        value.SqlReal(real_value) => number.real_is_nan(real_value),
        else => false,
      }
      if !is_null {
        return Ok(single_eval(subquery.QField(value: value_in, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
      }
      index += 1
    }
    return Ok(single_eval(subquery.QField(value: value.SqlNull, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
  }
  if lowered == "ifnull" {
    if call.args.len() != 2 {
      return Err(failure.DbError.Sql(message: "wrong number of arguments to function " + call.name + "()"))
    }
    let first = eval_query_expr(call.args[0], environment, runtime)?
    let first_item = synth_require_single(synth_empty(), first)?
    let first_value = first_item.state.values[0]
    let first_null = match first_value {
      value.SqlNull => true,
      value.SqlReal(real_value) => number.real_is_nan(real_value),
      else => false,
    }
    if !first_null {
      return Ok(single_eval(subquery.QField(value: first_value, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
    }
    let second = eval_query_expr(call.args[1], environment, runtime)?
    let second_item = synth_require_single(synth_empty(), second)?
    return Ok(single_eval(subquery.QField(value: second_item.state.values[0], affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
  }
  if lowered == "iif" or lowered == "if" {
    if call.args.len() < 2 {
      return Err(failure.DbError.Sql(message: "wrong number of arguments to function " + call.name + "()"))
    }
    var index = 0
    while index + 1 < call.args.len() {
      let condition = eval_query_expr(call.args[index], environment, runtime)?
      let condition_item = synth_require_single(synth_empty(), condition)?
      if arithmetic.truth_of(condition_item.state.values[0]) == value.IsTrue {
        let chosen = eval_query_expr(call.args[index + 1], environment, runtime)?
        let chosen_item = synth_require_single(synth_empty(), chosen)?
        return Ok(single_eval(subquery.QField(value: chosen_item.state.values[0], affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
      }
      index += 2
    }
    if index < call.args.len() {
      let fallback = eval_query_expr(call.args[index], environment, runtime)?
      let fallback_item = synth_require_single(synth_empty(), fallback)?
      return Ok(single_eval(subquery.QField(value: fallback_item.state.values[0], affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
    }
    return Ok(single_eval(subquery.QField(value: value.SqlNull, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: false)))
  }
  Err(failure.DbError.Mismatch(message: "not a lazy function"))
}

proc eval_function_q(call: ast.FunctionCall, original: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  if subquery.scalar_marker(original) != null { return evaluate_marker_scalar(original, environment, runtime) }
  if subquery.exists_marker(original) != null { return evaluate_marker_exists(original, environment, runtime) }
  if subquery.in_marker(original) != null { return evaluate_marker_in(original, environment, runtime) }
  if call.distinct or call.star or call.order_by.len() > 0 or call.filter != null or call.over != null {
    return Err(failure.DbError.Unsupported(feature: "aggregate or window function", message: "function call is not a scalar expression"))
  }
  let lowered = ascii_fold(call.name)
  let meta = subquery.first_explicit(call.args)
  if lowered == "coalesce" or lowered == "ifnull" or lowered == "iif" or lowered == "if" {
    return eval_lazy_function_q(lowered, call, meta, environment, runtime)
  }
  var operands: List[relation.Operand] = []
  var arg_index = 0
  while arg_index < call.args.len() {
    let evaluated = eval_query_expr(call.args[arg_index], environment, runtime)?
    let item = synth_require_single(synth_empty(), evaluated)?
    let field = evaluated.fields[0]
    let _ = item
    operands += [qfield_operand(field)?]
    arg_index += 1
  }
  match dispatch_function(lowered, operands, environment.facts) {
    Ok(result_opt) => {
      if result_opt == null {
        return Err(failure.DbError.Sql(message: "no such function: " + call.name))
      }
      let result = result_opt ?? relation.Operand(value: value.SqlNull, affinity: value.NoAffinity, collation: null, explicit: false, json: false)
      return Ok(single_eval(subquery.QField(value: result.value, affinity: value.NoAffinity, collation: meta, explicit: meta != null, json: result.json)))
    },
    Err(error_value) => return Err(error_value),
  }
}

pure unwrap_fts_call(expr: ast.Expr) -> ast.FunctionCall {
  match expr {
    ast.Function(call) => call,
    else => ast.FunctionCall(name: "", distinct: false, star: false, args: [], order_by: [], filter: null, over: null),
  }
}

proc eval_fts_arg_value(expr: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[value.Value, failure.DbError] {
  let evaluated = eval_query_expr(expr, environment, runtime)?
  if !evaluated.single or evaluated.fields.len() != 1 {
    return Err(failure.DbError.Sql(message: "row value misused"))
  }
  Ok(evaluated.fields[0].value)
}

pure fts_pattern_text(item: value.Value) -> Result[Str, failure.DbError] {
  match item {
    value.SqlNull => Err(failure.DbError.Sql(message: "fts5: syntax error near \"\"")),
    value.SqlText(data) => Ok(data.decode_lossy()),
    value.SqlInt(number_value) => Ok(f"{number_value}"),
    value.SqlReal(number_value) => match number.real_to_text(number_value) {
      value.SqlText(data) => Ok(data.decode_lossy()),
      else => Ok(""),
    },
    value.SqlBlob(data) => Ok(data.decode_lossy()),
  }
}

proc fts_lookup_search(runtime: SourceRuntime, column: Str, expression: Str) -> Result[FtsSearchLookup, failure.DbError] {
  if runtime.fts == null {
    return Err(failure.DbError.Sql(message: "unable to use function MATCH in the requested context"))
  }
  for entry in runtime.fts.searches {
    if entry.column == column and entry.expression == expression {
      return Ok(FtsSearchLookup(search: entry.search, rowids: entry.rowids))
    }
  }
  let composed = compose_fts_expression(column, expression)
  let found = fts_read.search(runtime.fts.index, composed, runtime.limits)?
  var rowids: Map[Bool] = {}
  for hit in found.hits {
    rowids[f"{hit.rowid}"] = true
  }
  Ok(FtsSearchLookup(search: found, rowids: rowids))
}

proc eval_fts_match_call(expr: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  let call = unwrap_fts_call(expr)
  let call_args: List[ast.Expr] = call.args
  if call_args.len() != 4 {
    return Err(failure.DbError.Misuse(message: "malformed fts5 match expression"))
  }
  var table = ""
  match call_args[0] {
    ast.Literal(value.SqlText(data)) => { table = data.decode_lossy() },
    else => {},
  }
  if runtime.fts == null {
    return Err(failure.DbError.Sql(message: "unable to use function MATCH in the requested context"))
  }
  if !ident_eq(runtime.fts.binding.table, table) {
    return Err(failure.DbError.Sql(message: "unable to use function MATCH in the requested context"))
  }
  var column = ""
  match call_args[1] {
    ast.Literal(value.SqlText(data)) => { column = data.decode_lossy() },
    else => {},
  }
  let pattern_value = eval_fts_arg_value(call_args[3], environment, runtime)?
  let pattern_text = fts_pattern_text(pattern_value)?
  let rowid_value = eval_fts_arg_value(call_args[2], environment, runtime)?
  var rowid_value_int = 0
  match rowid_value {
    value.SqlInt(number_value) => { rowid_value_int = number_value },
    else => { return Ok(single_eval(plain_field(value.SqlInt(0), value.NoAffinity))) },
  }
  let lookup = fts_lookup_search(runtime, column, pattern_text)?
  let matched = lookup.rowids.get(f"{rowid_value_int}") is Ok(_)
  let answer = if matched { value.SqlInt(1) } else { value.SqlInt(0) }
  Ok(single_eval(plain_field(answer, value.NoAffinity)))
}

proc eval_fts_bm25_call(expr: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  let call = unwrap_fts_call(expr)
  let call_args: List[ast.Expr] = call.args
  if call_args.len() != 2 {
    return Err(failure.DbError.Misuse(message: "malformed fts5 bm25 expression"))
  }
  let rowid_value = eval_fts_arg_value(call_args[1], environment, runtime)?
  var rowid_value_int = 0
  match rowid_value {
    value.SqlInt(number_value) => { rowid_value_int = number_value },
    else => { return Ok(single_eval(plain_field(value.SqlReal(0.0), value.NoAffinity))) },
  }
  if runtime.fts != null {
    for entry in runtime.fts.searches {
      for hit in entry.search.hits {
        if hit.rowid == rowid_value_int {
          let weights: List[Float] = []
          let scored = fts_read.bm25_score(entry.search, hit, weights)
          return Ok(single_eval(plain_field(value.SqlReal(scored), value.NoAffinity)))
        }
      }
    }
  }
  Ok(single_eval(plain_field(value.SqlReal(0.0), value.NoAffinity)))
}

proc eval_query_expr(expr: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[subquery.QEval, failure.DbError] {
  match expr {
    ast.RowValue(items) => {
      var fields: List[subquery.QField] = []
      var index = 0
      while index < items.len() {
        let evaluated = eval_query_expr(items[index], environment, runtime)?
        if !evaluated.single or evaluated.fields.len() != 1 {
          return Err(failure.DbError.Sql(message: "row value misused"))
        }
        fields += [evaluated.fields[0]]
        index += 1
      }
      return Ok(subquery.QEval(single: false, fields: fields))
    },
    else => {},
  }
  match fts_call_kind(expr) {
    FtsCallMatch => { return eval_fts_match_call(expr, environment, runtime) },
    FtsCallBm25 => { return eval_fts_bm25_call(expr, environment, runtime) },
    FtsCallNone => {},
  }
  if !subquery.contains_marker(expr) and !expr_has_fts_call(expr) {
    let operand = rel_expr.evaluate(expr, environment, dispatch_function, no_subquery)?
    return Ok(single_eval(operand_to_qfield(operand)))
  }
  match expr {
    ast.Unary(op, inner) => {
      let evaluated = eval_query_expr(inner, environment, runtime)?
      let item = synth_require_single(synth_empty(), evaluated)?
      let field = evaluate_delegated(ast.Unary(op, item.expr), environment, item.state)?
      Ok(single_eval(field))
    },
    ast.Binary(op, left, right) => eval_binary_q(op, left, right, environment, runtime),
    ast.Pattern(test) => eval_pattern_q(test, environment, runtime),
    ast.Between(range) => eval_between_q(range, environment, runtime),
    ast.In(test) => {
      match test.source {
        ast.InList(items) => eval_in_list_q(test, items, expr, environment, runtime),
        ast.InSelect(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subquery was not compiled")),
        ast.InTable(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subquery was not compiled")),
      }
    },
    ast.Collate(inner, name) => {
      let evaluated = eval_query_expr(inner, environment, runtime)?
      let item = synth_require_single(synth_empty(), evaluated)?
      let _ = item
      let field = evaluated.fields[0]
      Ok(single_eval(subquery.QField(value: field.value, affinity: field.affinity, collation: name, explicit: true, json: field.json)))
    },
    ast.Cast(inner, declared) => {
      let evaluated = eval_query_expr(inner, environment, runtime)?
      let item = synth_require_single(synth_empty(), evaluated)?
      let field = evaluate_delegated(ast.Cast(item.expr, declared), environment, item.state)?
      Ok(single_eval(field))
    },
    ast.Case(node) => eval_case_q(node, expr, environment, runtime),
    ast.Function(call) => eval_function_q(call, expr, environment, runtime),
    ast.Exists(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subquery was not compiled")),
    ast.Scalar(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subquery was not compiled")),
    ast.Raise(_, _) => Err(failure.DbError.Sql(message: "RAISE() may only be used within a trigger-program")),
    else => Err(failure.DbError.Unsupported(feature: "subquery", message: "unexpected expression")),
  }
}

proc evaluate_expr_scalar(expr: ast.Expr, environment: relation.Env, runtime: SourceRuntime) -> Result[value.Value, failure.DbError] {
  let evaluated = eval_query_expr(expr, environment, runtime)?
  if !evaluated.single {
    return Err(failure.DbError.Sql(message: "row value misused"))
  }
  if evaluated.fields.len() == 0 { return Ok(value.SqlNull) }
  Ok(evaluated.fields[0].value)
}

pure scalar_value_of(entry: SubqueryEntry) -> fast_expr.ScalarValue? {
  match entry.body {
    Precompute(ok, stored_rows, _) => {
      if !ok { return null }
      if entry.columns.len() != 1 { return null }
      var item = value.SqlNull
      if stored_rows.len() > 0 and stored_rows[0].len() > 0 { item = stored_rows[0][0] }
      let out: fast_expr.ScalarValue? = fast_expr.ScalarValue(value: item, affinity: entry.columns[0].affinity)
      out
    },
    Live(_) => null,
    CorrelatedTable(_) => null,
  }
}

pure subquery_bindings(subqueries: List[SubqueryEntry]) -> List[fast_expr.SubqueryBinding?] {
  var out: List[fast_expr.SubqueryBinding?] = []
  for entry in subqueries {
    let membership = entry.membership
    if membership != null {
      let m = membership ?? fast_expr.InMembership(affinity: value.NoAffinity, collation: value.Binary, column_affinity: value.NoAffinity, column_collation: value.Binary, keys: {}, has_null: false, row_count: 0)
      let binding: fast_expr.SubqueryBinding? = fast_expr.BindingIn(m)
      out += [binding]
    } else {
      let scalar = scalar_value_of(entry)
      if scalar != null {
        let sv = scalar ?? fast_expr.ScalarValue(value: value.SqlNull, affinity: value.NoAffinity)
        let binding: fast_expr.SubqueryBinding? = fast_expr.BindingScalar(sv)
        out += [binding]
      } else {
        let missing: fast_expr.SubqueryBinding? = null
        out += [missing]
      }
    }
  }
  out
}

proc lookup_subquery_entry(entries: List[SubqueryEntry], index: Int) -> Result[SubqueryEntry, failure.DbError] {
  if index < 0 or index >= entries.len() {
    return Err(failure.DbError.Mismatch(message: "subquery plan index out of range"))
  }
  Ok(entries[index])
}

proc collect_scalar_rows(plan: QueryPlan, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Result[List[List[value.Value]], failure.DbError] {
  var rows: List[List[value.Value]] = []
  let attempt = try {
    for row in plan_rows(plan, outer_scopes, outer_rows, null) {
      rows += [row]
      break
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(rows),
    Err(error) => Err(to_db_error(error)),
  }
}

proc collect_in_rows(plan: QueryPlan, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]], limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  var rows: List[List[value.Value]] = []
  let attempt = try {
    for row in plan_rows(plan, outer_scopes, outer_rows, null) {
      if rows.len() >= limit {
        return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"subquery would hold {limit + 1} rows, exceeding the limit of {limit}"))
      }
      rows += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(rows),
    Err(error) => Err(to_db_error(error)),
  }
}

proc compile_nested_plan(ctx: CompileContext, select: ast.Select, outer_scopes: List[relation.Scope]) -> Result[QueryPlan, failure.DbError] {
  let child_depth = ctx.depth + 1
  if child_depth > ctx.limits.expression_depth {
    return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "subquery nesting exceeds the expression depth limit"))
  }
  let child = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: outer_scopes, depth: child_depth, probe: ctx.probe, view_stack: ctx.view_stack, aliases: ctx.aliases, ctes: ctx.ctes, cte_stack: ctx.cte_stack, recursive_binding: null, temp: ctx.temp)
  compile_select_with(child, select)
}

pure plan_table_info(plan: QueryPlan) -> TableSourcePlan? {
  match plan.source {
    PlanTable(info) => { let out: TableSourcePlan? = info; out },
    else => null,
  }
}

pure scalar_aggregate_output_ok(plan: QueryPlan) -> Bool {
  if plan.output.len() != 1 or plan.columns.len() != 1 { return false }
  match plan.output[0].source {
    OutputCompute(expr) => match expr {
      ast.Parameter(index) => index == plan.parameter_base,
      else => false,
    },
    else => false,
  }
}

proc try_build_correlated_table(ctx: CompileContext, plan: QueryPlan, outer_scopes: List[relation.Scope], kind: SubqueryKind) -> CorrelatedTablePlan? {
  if kind == SubqueryIn { return null }
  if ctx.snapshot.page_count > 32 { return null }
  if plan.compound_members != null or plan.values_rows != null { return null }
  if plan.windows.len() > 0 or plan.order_keys.len() > 0 or plan.distinct { return null }
  if plan.having != null or plan.limit != -1 or plan.offset != 0 { return null }
  let table_opt = plan_table_info(plan)
  if table_opt == null { return null }
  let table_info = table_opt
  if table_info.direction != tree.Forward or table_info.start_rowid != null or table_info.end_rowid != null { return null }
  let table = table_info.table
  if table.root_page == 0 or table.body.without_rowid { return null }
  let filter_opt = plan.filter
  if filter_opt == null { return null }
  let compiled = fast_expr.compile(filter_opt, plan.source_env.scopes + split_outer_scopes(outer_scopes), [])
  if compiled == null { return null }
  var want_count = false
  var agg_plan: CorrelatedAggregate? = null
  if kind == SubqueryScalar {
    let group_opt = plan.group
    if group_opt == null { return null }
    let group_plan = group_opt
    if group_plan.keys.len() != 0 or group_plan.aggregates.len() != 1 { return null }
    let agg = group_plan.aggregates[0]
    if !scalar_aggregate_output_ok(plan) { return null }
    let lower = ascii_fold(agg.call.name)
    let argc = agg.call.args.len()
    if lower == "count" and agg.call.star and argc == 0 {
      if agg.distinct or agg.call.distinct or agg.filter != null or agg.order_by.len() != 0 { return null }
      want_count = true
    } else {
      if agg.distinct or agg.call.distinct or agg.filter != null or agg.order_by.len() != 0 { return null }
      if agg.call.star or argc != 1 { return null }
      let is_aggregate = lower == "count" or lower == "sum" or lower == "total" or lower == "avg" or lower == "min" or lower == "max"
      if !is_aggregate or !plan.source_env.identity { return null }
      let compiled_arg = fast_expr.compile(agg.call.args[0], plan.source_env.scopes + split_outer_scopes(outer_scopes), [])
      if compiled_arg == null { return null }
      let arg_fast = compiled_arg
      let arg_col_opt = fast_expr.depth0_column(arg_fast)
      let coll_name_opt = fast_expr.operand_collation(arg_fast)
      var coll_opt: value.Collation? = null
      if coll_name_opt != null {
        let parsed_coll = match parse_collation(coll_name_opt ?? "") {
          Ok(kind) => { let found: value.Collation? = kind; found },
          Err(_) => null,
        }
        if parsed_coll == null { return null }
        coll_opt = parsed_coll
      }
      let outer_only = !fast_expr.references_depth(arg_fast, 0)
      let built_agg = CorrelatedAggregate(name: lower, argc: argc, column: arg_col_opt, fast: arg_fast, outer_only: outer_only, affinity: fast_expr.operand_affinity(arg_fast), collation: coll_opt, explicit: fast_expr.operand_explicit(arg_fast))
      agg_plan = built_agg
    }
  } else {
    if plan.group != null { return null }
  }
  var rows: List[List[value.Value]] = []
  var too_many = false
  let attempt = try {
    for row in catalog.scan_rows(ctx.snapshot, table, ctx.max_payload) {
      if rows.len() >= 256 {
        too_many = true
        break
      }
      var source_values = row.values
      source_values += [value.SqlInt(row.rowid ?? 0)]
      rows += [source_values]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => {},
    Err(_) => { return null },
  }
  if too_many { return null }
  var conds_opt: List[fast_expr.InnerComparison]? = null
  var sorted_opt: CorrelatedSorted? = null
  let outer_depth = split_outer_scopes(outer_scopes).len()
  if plan.source_env.identity {
    let extracted = fast_expr.extract_inner_comparisons(compiled)
    if extracted != null {
      let cond_list = extracted
      if cond_list.len() > 0 {
        conds_opt = cond_list
        let first_cond = cond_list[0]
        sorted_opt = build_correlated_sorted(rows, first_cond)
      }
    }
  }
  let out: CorrelatedTablePlan? = CorrelatedTablePlan(rows: rows, filter: compiled, inner_env: plan.source_env, want_count: want_count, conds: conds_opt, sorted0: sorted_opt, outer_depth: outer_depth, agg: agg_plan)
  out
}

pure parse_in_left_collation(left: InLeft, right_name: Str) -> Result[value.Collation, failure.DbError] {
  if left.explicit and left.collation != null {
    return subquery.parse_collation(left.collation ?? "")
  }
  if left.collation != null {
    return subquery.parse_collation(left.collation ?? "")
  }
  subquery.parse_collation(right_name)
}

pure in_effective_collation(left_collation: Str?, left_explicit: Bool, right_collation: Str) -> Result[value.Collation, failure.DbError] {
  if left_explicit and left_collation != null {
    return subquery.parse_collation(left_collation ?? "")
  }
  if left_collation != null {
    return subquery.parse_collation(left_collation ?? "")
  }
  subquery.parse_collation(right_collation)
}

proc in_left_from_expr(expr: ast.Expr, scopes: List[relation.Scope]) -> InLeft? {
  let affinity_opt = match expr_affinity(expr, scopes) {
    Ok(kind) => { let found: value.Affinity? = kind; found },
    Err(_) => null,
  }
  let info_opt = match expr_collation_info(expr, scopes) {
    Ok(info) => { let found: CollInfo? = info; found },
    Err(_) => null,
  }
  if affinity_opt == null or info_opt == null { return null }
  let affinity = affinity_opt ?? value.NoAffinity
  let info = info_opt ?? CollInfo(kind: value.Binary, explicit: false, has: false)
  let coll: Str? = if info.has { subquery.collation_name(info.kind) } else { null }
  let out: InLeft? = InLeft(affinity: affinity, collation: coll, explicit: info.explicit)
  out
}

proc build_in_membership(columns: List[ColumnMeta], rows: List[List[value.Value]], in_left: InLeft?) -> InMembership? {
  let left_opt = in_left
  if left_opt == null { return null }
  let left = left_opt ?? InLeft(affinity: value.NoAffinity, collation: null, explicit: false)
  if columns.len() != 1 { return null }
  let right_name = subquery.collation_name(columns[0].collation)
  let affinity_kind = compare_pair_affinity(left.affinity, columns[0].affinity)
  if !affinity_conversion_independent(affinity_kind) { return null }
  let collation_opt = match parse_in_left_collation(left, right_name) {
    Ok(kind) => { let found: value.Collation? = kind; found },
    Err(_) => null,
  }
  if collation_opt == null { return null }
  let collation_kind = collation_opt ?? value.Binary
  var keys: Map[Bool] = {}
  var has_null = false
  var row_count = 0
  for row in rows {
    if row.len() != 1 { return null }
    row_count += 1
    let converted = affinity.comparison_pair(affinity_kind, row[0], row[0]).right
    if corr_is_null(converted) {
      has_null = true
    } else {
      keys[sort.value_key(converted, collation_kind)] = true
    }
  }
  let out: InMembership? = InMembership(affinity: affinity_kind, collation: collation_kind, column_affinity: columns[0].affinity, column_collation: columns[0].collation, keys: keys, has_null: has_null, row_count: row_count)
  out
}

proc membership_applies(membership: InMembership, subject: subquery.QEval, columns: List[ColumnMeta]) -> Result[Bool, failure.DbError] {
  if !subject.single or subject.fields.len() != 1 or columns.len() != 1 { return Ok(false) }
  let left = subject.fields[0]
  let right_name = subquery.collation_name(columns[0].collation)
  let affinity_kind = compare_pair_affinity(left.affinity, columns[0].affinity)
  if affinity_kind != membership.affinity { return Ok(false) }
  let collation_kind = in_effective_collation(left.collation, left.explicit, right_name)?
  Ok(collation_kind == membership.collation)
}

pure local_column_name(table: schema.Table, reference: ast.ColumnRef) -> Bool {
  if reference.schema != null and !ident_eq(reference.schema ?? "", "main") { return false }
  let folded = ascii_fold(reference.name)
  for column in table.columns {
    if ascii_fold(column.definition.name) == folded { return true }
  }
  if !table.body.without_rowid and is_rowid_name(reference.name) { return true }
  reference.double_quoted and reference.table == null and reference.schema == null
}

pure local_expr_only(expr: ast.Expr, table: schema.Table, source_names: List[Str]) -> Bool {
  match expr {
    ast.Literal(_) => true,
    ast.Boolean(_) => true,
    ast.Parameter(_) => true,
    ast.Column(reference) => {
      if reference.table != null {
        let folded = ascii_fold(reference.table ?? "")
        var matched = false
        for name in source_names {
          if name == folded { matched = true }
        }
        if !matched { return false }
      }
      local_column_name(table, reference)
    },
    ast.Unary(_, inner) => local_expr_only(inner, table, source_names),
    ast.Collate(inner, _) => local_expr_only(inner, table, source_names),
    ast.Cast(inner, _) => local_expr_only(inner, table, source_names),
    ast.Binary(_, left, right) => local_expr_only(left, table, source_names) and local_expr_only(right, table, source_names),
    ast.Pattern(test) => {
      if !local_expr_only(test.subject, table, source_names) { return false }
      if !local_expr_only(test.pattern, table, source_names) { return false }
      if test.escape != null { return local_expr_only(test.escape ?? ast.Literal(value.SqlNull), table, source_names) }
      true
    },
    ast.Between(range) => local_expr_only(range.subject, table, source_names) and local_expr_only(range.low, table, source_names) and local_expr_only(range.high, table, source_names),
    ast.In(test) => {
      if !local_expr_only(test.subject, table, source_names) { return false }
      match test.source {
        ast.InList(items) => {
          for item in items {
            if !local_expr_only(item, table, source_names) { return false }
          }
          true
        },
        else => false,
      }
    },
    ast.Case(node) => {
      if node.subject != null and !local_expr_only(node.subject ?? ast.Literal(value.SqlNull), table, source_names) { return false }
      for arm in node.arms {
        if !local_expr_only(arm.condition, table, source_names) { return false }
        if !local_expr_only(arm.result, table, source_names) { return false }
      }
      if node.otherwise != null { return local_expr_only(node.otherwise ?? ast.Literal(value.SqlNull), table, source_names) }
      true
    },
    ast.Function(call) => {
      if call.over != null { return false }
      for arg in call.args {
        if !local_expr_only(arg, table, source_names) { return false }
      }
      for term in call.order_by {
        if !local_expr_only(term.expr, table, source_names) { return false }
      }
      if call.filter != null { return local_expr_only(call.filter ?? ast.Literal(value.SqlNull), table, source_names) }
      true
    },
    ast.RowValue(items) => {
      for item in items {
        if !local_expr_only(item, table, source_names) { return false }
      }
      true
    },
    else => false,
  }
}

pure select_local_only(select: ast.Select, schema: schema.Schema) -> Bool {
  if select.with_clause != null { return false }
  let core = match select.body {
    ast.Core(found) => found,
    else => { return false },
  }
  if core.group_by.len() > 0 or core.having != null or core.windows.len() > 0 { return false }
  let source = match core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex)) {
    ast.FromTable(ts) => ts,
    else => { return false },
  }
  if source.table.schema != null and !ident_eq(source.table.schema ?? "", "main") { return false }
  let table_opt = match schema.tables.get(ascii_fold(source.table.name)) {
    Ok(found) => { let out: schema.Table? = found; out },
    Err(_) => null,
  }
  if table_opt == null { return false }
  let table = table_opt ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
  var source_names: List[Str] = []
  if source.alias != null {
    source_names += [ascii_fold(source.alias ?? "")] 
  } else {
    source_names += [ascii_fold(source.table.name)]
  }
  for column in core.columns {
    match column {
      ast.Output(entry) => {
        if !local_expr_only(entry.expr, table, source_names) { return false }
      },
      ast.TableColumns(qualifier) => {
        let folded = ascii_fold(qualifier)
        var matched = false
        for name in source_names {
          if name == folded { matched = true }
        }
        if !matched { return false }
      },
      ast.AllColumns => {},
    }
  }
  if core.filter != null and !local_expr_only(core.filter ?? ast.Literal(value.SqlNull), table, source_names) { return false }
  for term in select.order_by {
    if !local_expr_only(term.expr, table, source_names) { return false }
  }
  if select.limit != null and !local_expr_only(select.limit ?? ast.Literal(value.SqlNull), table, source_names) { return false }
  if select.offset != null and !local_expr_only(select.offset ?? ast.Literal(value.SqlNull), table, source_names) { return false }
  true
}

proc build_subquery_entry(ctx: CompileContext, select: ast.Select, outer_scopes: List[relation.Scope], kind: SubqueryKind, in_left: InLeft?) -> Result[SubqueryEntry, failure.DbError] {
  let plan = compile_nested_plan(ctx, select, outer_scopes)?
  if ctx.probe {
    return Ok(SubqueryEntry(columns: plan.columns, body: Precompute(true, [], null), membership: null))
  }
  var probe_ok = true
  if !select_local_only(select, ctx.schema) {
    let probe_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: [], depth: ctx.depth + 1, probe: true, view_stack: ctx.view_stack, aliases: [], ctes: ctx.ctes, cte_stack: ctx.cte_stack, recursive_binding: null, temp: ctx.temp)
    probe_ok = match compile_select_with(probe_ctx, select) {
      Ok(_) => true,
      Err(_) => false,
    }
  }
  if !probe_ok {
    let correlated = try_build_correlated_table(ctx, plan, outer_scopes, kind)
    if correlated != null {
      return Ok(SubqueryEntry(columns: plan.columns, body: CorrelatedTable(correlated), membership: null))
    }
    return Ok(SubqueryEntry(columns: plan.columns, body: Live(plan), membership: null))
  }
  let live_entry = SubqueryEntry(columns: plan.columns, body: Live(plan), membership: null)
  let compile_env = relation.Env(scopes: [], rows: [], parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits)
  let mode = match kind {
    SubqueryScalar => 0,
    SubqueryExists => 1,
    SubqueryIn => 2,
  }
  let limit = if kind == SubqueryIn { ctx.limits.sort_rows } else { 1 }
  match invoke_subquery(live_entry, mode, compile_env, limit) {
    Ok(rows) => {
      var stored_rows = rows
      if kind == SubqueryExists {
        stored_rows = []
        if rows.len() > 0 { stored_rows += [[]] }
      }
      var membership_opt: InMembership? = null
      if kind == SubqueryIn {
        membership_opt = build_in_membership(plan.columns, stored_rows, in_left)
      }
      Ok(SubqueryEntry(columns: plan.columns, body: Precompute(true, stored_rows, null), membership: membership_opt))
    },
    Err(error) => Ok(SubqueryEntry(columns: plan.columns, body: Precompute(false, [], error), membership: null)),
  }
}

proc evaluate_compiled_constant(ctx: CompileContext, expr: ast.Expr, subs_in: List[SubqueryEntry]) -> Result[value.Value, failure.DbError] {
  let runtime = SourceRuntime(snapshot: ctx.snapshot, max_payload: ctx.max_payload, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, subqueries: subs_in, outer_scopes: [], outer_rows: [], working_row: null, fts: null, temp_snapshot: ctx.temp.snapshot)
  let env = relation.Env(scopes: [empty_scope()], rows: [[]], parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits)
  evaluate_expr_scalar(expr, env, runtime)
}

pure runtime_of(plan: QueryPlan, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]], working_row: List[value.Value]?) -> SourceRuntime {
  SourceRuntime(snapshot: plan.snapshot, max_payload: plan.max_payload, parameters: plan.parameters, facts: plan.facts, limits: plan.limits, subqueries: plan.subqueries, outer_scopes: outer_scopes, outer_rows: outer_rows, working_row: working_row, fts: plan.fts, temp_snapshot: plan.temp_snapshot)
}

pure plan_env(scopes: List[relation.Scope], split_rows: List[List[value.Value]], parameters: List[value.Value], runtime: SourceRuntime) -> relation.Env {
  relation.Env(scopes: scopes + runtime.outer_scopes, rows: split_rows + runtime.outer_rows, parameters: parameters, facts: runtime.facts, limits: runtime.limits)
}

pure null_values(count: Int) -> List[value.Value] {
  var out: List[value.Value] = []
  var index = 0
  while index < count {
    out += [value.SqlNull]
    index += 1
  }
  out
}

pure check_join_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"join would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

pure join_row_key(keys: List[JoinKeyPlan], use_left: Bool, row: List[value.Value], parameters: List[value.Value]) -> Str? {
  var out = ""
  var index = 0
  while index < keys.len() {
    let key = keys[index]
    let expr = if use_left { key.left } else { key.right }
    let raw = fast_expr.eval(expr, [row], parameters)
    let converted = affinity.comparison_pair(key.affinity, raw, raw).left
    match converted {
      value.SqlNull => { let absent: Str? = null; return absent },
      else => {},
    }
    if index > 0 { out += "|" }
    out += sort.value_key(converted, key.collation)
    index += 1
  }
  let present: Str? = out
  present
}

proc join_candidate_matches_fast(plan: JoinPlan, runtime: SourceRuntime, left_row: List[value.Value], right_row: List[value.Value], combined_row: List[value.Value], on_fast: fast_expr.FExpr?, using_fast: fast_expr.FExpr?) -> Result[Bool, failure.DbError] {
  if plan.using_expr != null {
    let values = join_layout.using_values(plan.layout, left_row, right_row)
    if using_fast != null {
      let eval_rows = [values] + runtime.outer_rows
      if fast_expr.eval_truth(using_fast, eval_rows, runtime.parameters) != value.IsTrue {
        return Ok(false)
      }
    } else {
      let env = plan_env([plan.using_scope], [values], runtime.parameters, runtime)
      let result = evaluate_expr_scalar(plan.using_expr ?? ast.Literal(value.SqlNull), env, runtime)?
      if arithmetic.truth_of(result) != value.IsTrue {
        return Ok(false)
      }
    }
  }
  if plan.on != null {
    if on_fast != null {
      let eval_rows = env_split_rows(plan.on_env, combined_row) + runtime.outer_rows
      if fast_expr.eval_truth(on_fast, eval_rows, runtime.parameters) != value.IsTrue {
        return Ok(false)
      }
    } else {
      let env_rows = env_split_rows(plan.on_env, combined_row)
      let env = plan_env(plan.on_env.scopes, env_rows, runtime.parameters, runtime)
      let result = evaluate_expr_scalar(plan.on ?? ast.Literal(value.SqlNull), env, runtime)?
      if arithmetic.truth_of(result) != value.IsTrue {
        return Ok(false)
      }
    }
  }
  Ok(true)
}

stream function_rows(info: FunctionPlan, runtime: SourceRuntime, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  if info.name == "pragma_table_info" or info.name == "pragma_table_xinfo" {
    let env = plan_env(outer_scopes, outer_rows, runtime.parameters, runtime)
    var arg_values: List[value.Value] = []
    for arg in info.args {
      let operand = evaluate_expr_scalar(arg, env, runtime)?
      arg_values += [operand]
    }
    let outcome = pragma.table_function(runtime.snapshot, runtime.limits, info.name, arg_values)?
    match outcome {
      pragma.PragmaTable(data) => {
        var rowid = 1
        for values in data.rows {
          var full: List[value.Value] = values
          full = full + [value.SqlInt(rowid)]
          yield full
          rowid += 1
        }
      },
      pragma.UnknownFunction => {}
    }
  }
  if info.name == "json_each" and info.args.len() > 0 {
    let env = plan_env(outer_scopes, outer_rows, runtime.parameters, runtime)
    let input = evaluate_expr_scalar(info.args[0], env, runtime)?
    var path_value: value.Value = value.SqlText(bytes.from_text("$"))
    if info.args.len() == 2 {
      let path_value_in = evaluate_expr_scalar(info.args[1], env, runtime)?
      path_value = path_value_in
    }
    var rowid = 0
    for row in fn_json.each(input, path_value) {
      var values = row
      values += [value.SqlInt(rowid)]
      yield values
      rowid += 1
    }
  }
}

pure check_recursive_limit(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.compound_terms {
    return Err(failure.DbError.ResourceLimit(limit: "compound_terms", message: f"recursive query would generate {held + 1} rows, exceeding the limit of {limits.compound_terms}"))
  }
  Ok(())
}

pure recursive_collations(info: RecursiveCtePlan) -> List[value.Collation] {
  var collations: List[value.Collation] = []
  for column in info.columns {
    collations += [column.collation]
  }
  collations
}

stream recursive_cte_rows(info: RecursiveCtePlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  if info.limit != 0 {
    let collations = recursive_collations(info)
    let has_limit = info.limit >= 0
    var max_total = -1
    if has_limit {
      if info.offset > 9223372036854775807 - info.limit {
        max_total = 9223372036854775807
      } else {
        max_total = info.offset + info.limit
      }
    }
    var seen: Map[Bool] = {}
    var queue: List[List[value.Value]] = []
    var head = 0
    var generated = 0
    var stop = false
    for term in info.initial {
      if stop { break }
      for row in execute_plan(term, runtime.outer_scopes, runtime.outer_rows, null) {
        if stop { break }
        var skip_row = false
        var row_key = ""
        if info.distinct {
          row_key = sort.row_key(row, collations)
          match seen.get(row_key) {
            Ok(_) => { skip_row = true },
            Err(_) => {},
          }
        }
        if !skip_row {
          let _capacity = check_recursive_limit(generated, runtime.limits)?
          if info.distinct { seen[row_key] = true }
          queue += [row]
          if generated >= info.offset { yield row }
          generated += 1
          if has_limit and generated >= max_total { stop = true }
        }
      }
    }
    while !stop and head < queue.len() {
      let working = queue[head]
      head += 1
      for term in info.recursive {
        if stop { break }
        for row in execute_plan(term, runtime.outer_scopes, runtime.outer_rows, working) {
          if stop { break }
          var skip_row = false
          var row_key = ""
          if info.distinct {
            row_key = sort.row_key(row, collations)
            match seen.get(row_key) {
              Ok(_) => { skip_row = true },
              Err(_) => {},
            }
          }
          if !skip_row {
            let _capacity = check_recursive_limit(generated, runtime.limits)?
            if info.distinct { seen[row_key] = true }
            queue += [row]
            if generated >= info.offset { yield row }
            generated += 1
            if has_limit and generated >= max_total { stop = true }
          }
        }
      }
    }
  }
}

pure join_step_flattenable(plan: JoinPlan) -> Bool {
  let kind_ok = match plan.kind {
    ast.InnerJoin => true,
    ast.CrossJoin => true,
    else => false,
  }
  if !kind_ok { return false }
  if plan.using_expr != null or plan.using_scope.columns.len() != 0 { return false }
  if plan.right_correlated { return false }
  let left_count = plan.left_scope.columns.len()
  let right_count = plan.right_scope.columns.len()
  if plan.layout.slots.len() != left_count + right_count { return false }
  var left_index = 0
  while left_index < left_count {
    let left_ok = match plan.layout.slots[left_index] {
      join_layout.JoinLeft(index) => index == left_index,
      else => false,
    }
    if !left_ok { return false }
    left_index += 1
  }
  var right_index = 0
  while right_index < right_count {
    let right_ok = match plan.layout.slots[left_count + right_index] {
      join_layout.JoinRight(index) => index == right_index,
      else => false,
    }
    if !right_ok { return false }
    right_index += 1
  }
  true
}

proc build_join_chain(plan: JoinPlan) -> JoinChain? {
  if !join_step_flattenable(plan) { return null }
  var top_down: List[JoinPlan] = []
  var base: SourcePlan = PlanNone
  var cursor = plan
  loop {
    top_down += [cursor]
    match cursor.left {
      PlanJoin(left_join) => {
        if join_step_flattenable(left_join) {
          cursor = left_join
        } else {
          base = PlanJoin(left_join)
          break
        }
      },
      other => {
        base = other
        break
      },
    }
  }
  var steps: List[JoinPlan] = []
  var index = top_down.len()
  while index > 0 {
    index -= 1
    steps += [top_down[index]]
  }
  let out: JoinChain? = JoinChain(base: base, steps: steps)
  out
}

pure chain_start(has_keys: Bool, keys: List[JoinKeyPlan], buckets: Map[IndexBucket], left_row: List[value.Value], parameters: List[value.Value]) -> ChainCandidates {
  if has_keys {
    let left_key = join_row_key(keys, true, left_row, parameters)
    if left_key == null { return ChainCandidates(pos: -1, chain: []) }
    match buckets.get(left_key ?? "") {
      Ok(found) => {
        let chosen = ChainCandidates(pos: found.len() - 1, chain: found)
        chosen
      },
      Err(_) => ChainCandidates(pos: -1, chain: []),
    }
  } else {
    ChainCandidates(pos: 0, chain: [])
  }
}

pure parse_reorder_operand(expr: ast.Expr, leaf_scopes: List[relation.Scope]) -> ReorderOperand? {
  match expr {
    ast.Literal(value.SqlInt(integer)) => {
      let out: ReorderOperand? = ReorderOperand(is_column: false, leaf: -1, position: -1, affinity: value.NoAffinity, collation_name: null, literal: integer)
      out
    },
    ast.Column(reference) => {
      var found_leaf = -1
      var found_position = -1
      var found_affinity = value.NoAffinity
      var found_collation: Str? = null
      var count = 0
      var depth = 0
      while depth < leaf_scopes.len() {
        let scope = leaf_scopes[depth]
        match resolve_column_ref(reference, [scope]) {
          Ok(found) => match found {
            ColumnFound(_, position, _) => {
              count += 1
              found_leaf = depth
              found_position = position
              let column = scope.columns[position]
              found_affinity = column.affinity
              if column.rowid { found_collation = null } else { found_collation = subquery.collation_name(column.collation) }
            },
            else => {},
          },
          Err(_) => {},
        }
        depth += 1
      }
      if count == 1 {
        let out: ReorderOperand? = ReorderOperand(is_column: true, leaf: found_leaf, position: found_position, affinity: found_affinity, collation_name: found_collation, literal: 0)
        out
      } else {
        null
      }
    },
    else => null,
  }
}

pure parse_reorder_predicate(expr: ast.Expr, leaf_scopes: List[relation.Scope]) -> ReorderPredicate? {
  match expr {
    ast.Binary(ast.Equal, left, right) => {
      let left_parsed = parse_reorder_operand(left, leaf_scopes)
      if left_parsed == null { return null }
      let right_parsed = parse_reorder_operand(right, leaf_scopes)
      if right_parsed == null { return null }
      let lo = left_parsed ?? ReorderOperand(is_column: false, leaf: -1, position: -1, affinity: value.NoAffinity, collation_name: null, literal: 0)
      let ro = right_parsed ?? ReorderOperand(is_column: false, leaf: -1, position: -1, affinity: value.NoAffinity, collation_name: null, literal: 0)
      if !lo.is_column and !ro.is_column { return null }
      var leaves: List[Int] = []
      if lo.is_column { leaves += [lo.leaf] }
      if ro.is_column and !list_has_int(leaves, ro.leaf) { leaves += [ro.leaf] }
      let out: ReorderPredicate? = ReorderPredicate(left: lo, right: ro, leaves: leaves)
      out
    },
    else => null,
  }
}

proc collect_reorder_predicates(chain: JoinChain, leaf_scopes: List[relation.Scope]) -> List[ReorderPredicate]? {
  var preds: List[ReorderPredicate] = []
  var step_index = 0
  while step_index < chain.steps.len() {
    let step = chain.steps[step_index]
    if step.on != null {
      for conjunct in split_and_conjuncts(step.on ?? ast.Literal(value.SqlNull)) {
        let parsed = parse_reorder_predicate(conjunct, leaf_scopes)
        if parsed == null { return null }
        preds += [parsed ?? ReorderPredicate(left: ReorderOperand(is_column: false, leaf: -1, position: -1, affinity: value.NoAffinity, collation_name: null, literal: 0), right: ReorderOperand(is_column: false, leaf: -1, position: -1, affinity: value.NoAffinity, collation_name: null, literal: 0), leaves: [])]
      }
    }
    step_index += 1
  }
  preds
}

pure reorder_operand_fexpr(op: ReorderOperand, offset: Int) -> fast_expr.FExpr {
  if op.is_column {
    fast_expr.FColumn(0, offset + op.position, op.affinity, op.collation_name)
  } else {
    fast_expr.FLiteral(value.SqlInt(op.literal))
  }
}

proc reorder_predicate_fexpr(pred: ReorderPredicate, offsets: List[Int], use_offsets: Bool) -> fast_expr.FExpr? {
  var left_offset = 0
  if pred.left.is_column and use_offsets { left_offset = offsets[pred.left.leaf] }
  var right_offset = 0
  if pred.right.is_column and use_offsets { right_offset = offsets[pred.right.leaf] }
  let left_fast = reorder_operand_fexpr(pred.left, left_offset)
  let right_fast = reorder_operand_fexpr(pred.right, right_offset)
  let affinity_kind = fast_expr.compare_affinity_of(left_fast, right_fast)
  let coll_opt = fast_expr.compare_collation_of(left_fast, right_fast)
  if coll_opt == null { return null }
  let out: fast_expr.FExpr? = fast_expr.FCompare(ast.Equal, left_fast, right_fast, affinity_kind, coll_opt ?? value.Binary, null, false)
  out
}

proc try_build_reorder(chain: JoinChain) -> ReorderPlan? {
  let step_count = chain.steps.len()
  if step_count < 4 { return null }
  var all_connected = true
  var check_index = 0
  while check_index < step_count {
    if chain.steps[check_index].keys.len() == 0 { all_connected = false }
    check_index += 1
  }
  if all_connected { return null }
  let leaf_count = step_count + 1
  var leaf_sources: List[SourcePlan] = [chain.base]
  var leaf_scopes: List[relation.Scope] = [chain.steps[0].left_scope]
  var li = 0
  while li < step_count {
    leaf_sources += [chain.steps[li].right]
    leaf_scopes += [chain.steps[li].right_scope]
    li += 1
  }
  var conjuncts: List[ast.Expr] = []
  var ci = 0
  while ci < step_count {
    let on_opt = chain.steps[ci].on
    if on_opt != null {
      for conjunct in split_and_conjuncts(on_opt ?? ast.Literal(value.SqlNull)) {
        conjuncts += [conjunct]
      }
    }
    ci += 1
  }
  if conjuncts.len() == 0 { return null }
  var edges: List[ReorderEdge] = []
  var leaf_exprs: List[List[fast_expr.FExpr]] = []
  var empty_leaves = 0
  while empty_leaves < leaf_count {
    leaf_exprs += [[]]
    empty_leaves += 1
  }
  for conjunct in conjuncts {
    if subquery.contains_marker(conjunct) { return null }
    let parsed = parse_reorder_predicate(conjunct, leaf_scopes)
    if parsed != null {
      let pred = parsed ?? ReorderPredicate(left: ReorderOperand(is_column: false, leaf: -1, position: -1, affinity: value.NoAffinity, collation_name: null, literal: 0), right: ReorderOperand(is_column: false, leaf: -1, position: -1, affinity: value.NoAffinity, collation_name: null, literal: 0), leaves: [])
      if pred.leaves.len() == 2 {
        edges += [ReorderEdge(left: pred.left, right: pred.right)]
      } else if pred.leaves.len() == 1 {
        let leaf = pred.leaves[0]
        let compiled = fast_expr.compile(conjunct, [leaf_scopes[leaf]], [])
        if compiled == null { return null }
        var chosen = leaf_exprs[leaf]
        chosen += [compiled ?? fast_expr.FLiteral(value.SqlNull)]
        leaf_exprs = leaf_exprs[..leaf] + [chosen] + leaf_exprs[leaf + 1..]
      } else {
        return null
      }
    } else {
      var found_leaf = -1
      var found_count = 0
      var found_expr: fast_expr.FExpr? = null
      var candidate_leaf = 0
      while candidate_leaf < leaf_count {
        let compiled = fast_expr.compile(conjunct, [leaf_scopes[candidate_leaf]], [])
        if compiled != null {
          found_count += 1
          found_leaf = candidate_leaf
          found_expr = compiled
        }
        candidate_leaf += 1
      }
      if found_count != 1 { return null }
      var chosen = leaf_exprs[found_leaf]
      chosen += [found_expr ?? fast_expr.FLiteral(value.SqlNull)]
      leaf_exprs = leaf_exprs[..found_leaf] + [chosen] + leaf_exprs[found_leaf + 1..]
    }
  }
  var has_any_filter = false
  for items in leaf_exprs {
    if items.len() > 0 { has_any_filter = true }
  }
  if edges.len() == 0 and !has_any_filter { return null }
  var estimates: List[Int] = []
  var ei = 0
  while ei < leaf_count {
    estimates += [reorder_leaf_estimate(leaf_sources[ei], leaf_scopes[ei])]
    ei += 1
  }
  var seed = -1
  var si = 0
  while si < leaf_count {
    var has_edge = false
    for edge in edges {
      if edge.left.leaf == si or edge.right.leaf == si { has_edge = true }
    }
    if has_edge and (seed < 0 or estimates[si] < estimates[seed]) { seed = si }
    si += 1
  }
  if seed < 0 {
    seed = 0
    si = 1
    while si < leaf_count {
      if estimates[si] < estimates[seed] { seed = si }
      si += 1
    }
  }
  var order: List[Int] = [seed]
  var joined_flags: List[Bool] = []
  var fi = 0
  while fi < leaf_count { joined_flags += [false]; fi += 1 }
  joined_flags[seed] = true
  while order.len() < leaf_count {
    var best = -1
    var best_links = 0
    var best_est = 0
    var candidate = 0
    while candidate < leaf_count {
      if !joined_flags[candidate] {
        var links = 0
        for edge in edges {
          if edge.left.leaf == candidate and joined_flags[edge.right.leaf] { links += 1 }
          if edge.right.leaf == candidate and joined_flags[edge.left.leaf] { links += 1 }
        }
        if links > 0 {
          if best < 0 or links > best_links or (links == best_links and estimates[candidate] < best_est) {
            best = candidate
            best_links = links
            best_est = estimates[candidate]
          }
        }
      }
      candidate += 1
    }
    if best < 0 {
      candidate = 0
      while candidate < leaf_count {
        if !joined_flags[candidate] {
          if best < 0 or estimates[candidate] < best_est {
            best = candidate
            best_est = estimates[candidate]
          }
        }
        candidate += 1
      }
    }
    if best < 0 { return null }
    order += [best]
    joined_flags[best] = true
  }
  var order_pos: List[Int] = []
  var order_offset: List[Int] = []
  var pi = 0
  while pi < leaf_count {
    order_pos += [-1]
    order_offset += [0]
    pi += 1
  }
  var running_offset = 0
  var oi = 0
  while oi < order.len() {
    let leaf = order[oi]
    order_pos[leaf] = oi
    order_offset[leaf] = running_offset
    running_offset += leaf_scopes[leaf].columns.len()
    oi += 1
  }
  var steps: List[ReorderStep] = [ReorderStep(leaf: order[0], keys: [], filters: [])]
  var depth_index = 1
  while depth_index < leaf_count {
    let new_leaf = order[depth_index]
    var keys: List[ReorderKey] = []
    for edge in edges {
      var relevant = false
      var new_is_left = false
      if edge.left.leaf == new_leaf and order_pos[edge.right.leaf] < depth_index {
        relevant = true
        new_is_left = true
      } else if edge.right.leaf == new_leaf and order_pos[edge.left.leaf] < depth_index {
        relevant = true
        new_is_left = false
      }
      if relevant {
        let orig_left = reorder_operand_fexpr(edge.left, 0)
        let orig_right = reorder_operand_fexpr(edge.right, 0)
        let affinity_kind = fast_expr.compare_affinity_of(orig_left, orig_right)
        match affinity_kind {
          value.TextAffinity => { return null },
          else => {},
        }
        let coll_opt = fast_expr.compare_collation_of(orig_left, orig_right)
        if coll_opt == null { return null }
        let collation_kind = coll_opt ?? value.Binary
        if new_is_left {
          let leaf_fast = reorder_operand_fexpr(edge.left, 0)
          let joined_fast = reorder_operand_fexpr(edge.right, order_offset[edge.right.leaf])
          keys += [ReorderKey(leaf: leaf_fast, joined: joined_fast, affinity: affinity_kind, collation: collation_kind)]
        } else {
          let leaf_fast = reorder_operand_fexpr(edge.right, 0)
          let joined_fast = reorder_operand_fexpr(edge.left, order_offset[edge.left.leaf])
          keys += [ReorderKey(leaf: leaf_fast, joined: joined_fast, affinity: affinity_kind, collation: collation_kind)]
        }
      }
    }
    steps += [ReorderStep(leaf: new_leaf, keys: keys, filters: [])]
    depth_index += 1
  }
  let out: ReorderPlan? = ReorderPlan(order: order, steps: steps, leaf_filters: leaf_exprs, leaf_sources: leaf_sources, leaf_count: leaf_count)
  out
}

pure reorder_leaf_estimate(source: SourcePlan, scope: relation.Scope) -> Int {
  match source {
    PlanTable(info) => {
      if info.seek_rowid != null { return 1 }
      if info.probe != null { return 4 }
      if info.filters.len() > 0 { return 64 }
      1000
    },
    else => 1000 + scope.columns.len()
  }
}

pure reorder_filters_pass(filters: List[fast_expr.FExpr], row: List[value.Value], parameters: List[value.Value]) -> Bool {
  for filter in filters {
    if fast_expr.eval_truth(filter, [row], parameters) != value.IsTrue { return false }
  }
  true
}

pure convert_reorder_key(raw: value.Value, affinity_kind: value.Affinity) -> value.Value? {
  let converted = affinity.comparison_pair(affinity_kind, raw, raw).left
  if corr_is_null(converted) { return null }
  let out: value.Value? = converted
  out
}

pure leaf_hashed_key(keys: List[ReorderKey], row: List[value.Value], parameters: List[value.Value]) -> Str? {
  var out = ""
  var index = 0
  while index < keys.len() {
    let key = keys[index]
    let raw = fast_expr.eval(key.leaf, [row], parameters)
    let converted = convert_reorder_key(raw, key.affinity)
    if converted == null { return null }
    if index > 0 { out += "|" }
    out += sort.value_key(converted ?? value.SqlNull, key.collation)
    index += 1
  }
  let present: Str? = out
  present
}

pure joined_hashed_key(keys: List[ReorderKey], row: List[value.Value], parameters: List[value.Value]) -> Str? {
  var out = ""
  var index = 0
  while index < keys.len() {
    let key = keys[index]
    let raw = fast_expr.eval(key.joined, [row], parameters)
    let converted = convert_reorder_key(raw, key.affinity)
    if converted == null { return null }
    if index > 0 { out += "|" }
    out += sort.value_key(converted ?? value.SqlNull, key.collation)
    index += 1
  }
  let present: Str? = out
  present
}

pure reorder_probe(step: ReorderStep, rows: List[List[value.Value]], buckets: Map[IndexBucket], joined_row: List[value.Value], parameters: List[value.Value]) -> ChainCandidates {
  if step.keys.len() > 0 {
    let key = joined_hashed_key(step.keys, joined_row, parameters)
    if key == null { return ChainCandidates(pos: -1, chain: []) }
    match buckets.get(key ?? "") {
      Ok(found) => ChainCandidates(pos: found.len() - 1, chain: found),
      Err(_) => ChainCandidates(pos: -1, chain: []),
    }
  } else {
    ChainCandidates(pos: 0, chain: [])
  }
}

stream reordered_chain_rows(plan: ReorderPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  let leaf_count = plan.leaf_count
  var step_rows: List[List[List[value.Value]]] = []
  var step_buckets: List[Map[IndexBucket]] = []
  var init = 0
  while init < leaf_count {
    step_rows += [[]]
    step_buckets += [{}]
    init += 1
  }
  var materialize = 1
  while materialize < leaf_count {
    let step = plan.steps[materialize]
    let filters = plan.leaf_filters[step.leaf]
    var rows: List[List[value.Value]] = []
    var raw_count = 0
    for raw_row in source_plan_rows(plan.leaf_sources[step.leaf], runtime, [], []) {
      let _ = check_join_capacity(raw_count, runtime.limits)?
      raw_count += 1
      if reorder_filters_pass(filters, raw_row, runtime.parameters) {
        rows += [raw_row]
      }
    }
    step_rows[materialize] = rows
    if step.keys.len() > 0 {
      var buckets: Map[IndexBucket] = {}
      var row_index = 0
      while row_index < rows.len() {
        let hashed = leaf_hashed_key(step.keys, rows[row_index], runtime.parameters)
        if hashed != null {
          let key_text = hashed ?? ""
          match buckets.get(key_text) {
            Ok(existing) => { buckets[key_text] = [row_index] + existing },
            Err(_) => { buckets[key_text] = [row_index] },
          }
        }
        row_index += 1
      }
      step_buckets[materialize] = buckets
    }
    materialize += 1
  }
  let seed = plan.steps[0].leaf
  let seed_filters = plan.leaf_filters[seed]
  var level_left: List[List[value.Value]] = []
  var level_pos: List[Int] = []
  var level_chain: List[List[Int]] = []
  var leaf_rows: List[List[value.Value]] = []
  var fill = 0
  while fill < leaf_count {
    level_left += [[]]
    level_pos += [0]
    level_chain += [[]]
    leaf_rows += [[]]
    fill += 1
  }
  for seed_row in source_plan_rows(plan.leaf_sources[seed], runtime, [], []) {
    if !reorder_filters_pass(seed_filters, seed_row, runtime.parameters) { continue }
    leaf_rows[seed] = seed_row
    level_left[0] = seed_row
    let first = reorder_probe(plan.steps[1], step_rows[1], step_buckets[1], seed_row, runtime.parameters)
    level_pos[1] = first.pos
    level_chain[1] = first.chain
    if plan.steps[1].keys.len() > 0 {
      if first.pos < 0 { continue }
    } else if step_rows[1].len() == 0 {
      continue
    }
    var depth = 1
    while depth >= 1 {
      let step = plan.steps[depth]
      var found = false
      var matched: List[value.Value] = []
      var new_row: List[value.Value] = []
      while !found {
        var has_candidate = false
        var right_index = 0
        if step.keys.len() > 0 {
          let pos = level_pos[depth]
          if pos >= 0 {
            has_candidate = true
            right_index = level_chain[depth][pos]
            level_pos[depth] = pos - 1
          }
        } else {
          let pos = level_pos[depth]
          if pos < step_rows[depth].len() {
            has_candidate = true
            right_index = pos
            level_pos[depth] = pos + 1
          }
        }
        if !has_candidate { break }
        let right_row = step_rows[depth][right_index]
        let combined = level_left[depth - 1] + right_row
        if reorder_filters_pass(step.filters, combined, runtime.parameters) {
          found = true
          matched = combined
          new_row = right_row
        }
      }
      if !found {
        depth -= 1
      } else {
        level_left[depth] = matched
        leaf_rows[step.leaf] = new_row
        if depth == leaf_count - 1 {
          var out: List[value.Value] = []
          var out_index = 0
          while out_index < leaf_count {
            out += leaf_rows[out_index]
            out_index += 1
          }
          yield out
        } else {
          let next_depth = depth + 1
          let next_step = plan.steps[next_depth]
          let next_probe = reorder_probe(next_step, step_rows[next_depth], step_buckets[next_depth], matched, runtime.parameters)
          level_pos[next_depth] = next_probe.pos
          level_chain[next_depth] = next_probe.chain
          var can_descend = true
          if next_step.keys.len() > 0 {
            if next_probe.pos < 0 { can_descend = false }
          } else if step_rows[next_depth].len() == 0 {
            can_descend = false
          }
          if can_descend { depth = next_depth }
        }
      }
    }
  }
}

pure leaf_filters_pass(filters: List[fast_expr.FilterProgram], row: List[value.Value]) -> Bool {
  for filter in filters {
    if fast_expr.eval_filter_program(filter, row) != value.IsTrue { return false }
  }
  true
}

pure empty_filter_program() -> fast_expr.FilterProgram {
  fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0)
}

pure single_leaf_filter(conjunct: ast.Expr, scope: relation.Scope) -> fast_expr.FilterProgram? {
  if subquery.contains_marker(conjunct) { return null }
  if !expr_uses_scope(conjunct, scope) { return null }
  let compiled = fast_expr.compile(conjunct, [scope], [])
  if compiled == null { return null }
  let prog_opt = fast_expr.compile_filter(compiled ?? fast_expr.FLiteral(value.SqlNull))
  if prog_opt == null { return null }
  let prog = prog_opt ?? empty_filter_program()
  for pos in fast_expr.filter_positions(prog) {
    if pos < 0 or pos >= scope.columns.len() { return null }
  }
  prog_opt
}

pure and_chain(items: List[ast.Expr]) -> ast.Expr? {
  var combined: ast.Expr? = null
  for item in items {
    if combined == null {
      combined = item
    } else {
      combined = ast.Binary(ast.LogicalAnd, combined ?? item, item)
    }
  }
  combined
}

proc leaf_probe(ctx: CompileContext, info: TableSourcePlan, exprs: List[ast.Expr], scope: relation.Scope) -> IndexProbePlan? {
  if info.probe != null { return info.probe }
  if info.table.body.without_rowid or info.table.root_page == 0 { return null }
  let combined = and_chain(exprs)
  if combined == null { return null }
  choose_index_probe(ctx, info.table, combined ?? ast.Literal(value.SqlNull), scope)
}

pure with_leaf_filters(info: TableSourcePlan, progs: List[fast_expr.FilterProgram], probe: IndexProbePlan?) -> TableSourcePlan {
  TableSourcePlan(table: info.table, seek_rowid: info.seek_rowid, probe: probe, direction: info.direction, start_rowid: info.start_rowid, end_rowid: info.end_rowid, filters: info.filters + progs)
}

proc push_leaf_join_filters(ctx: CompileContext, plan: JoinPlan) -> JoinPlan {
  var new_left = match plan.left {
    PlanJoin(inner) => PlanJoin(push_leaf_join_filters(ctx, inner)),
    other => other,
  }
  var new_right = match plan.right {
    PlanJoin(inner) => PlanJoin(push_leaf_join_filters(ctx, inner)),
    other => other,
  }
  let inner_kind = match plan.kind {
    ast.InnerJoin => true,
    ast.CrossJoin => true,
    else => false,
  }
  let right_is_table = match plan.right {
    PlanTable(_) => true,
    else => false,
  }
  let left_is_table = match plan.left {
    PlanTable(_) => true,
    else => false,
  }
  if inner_kind and plan.using_expr == null and plan.using_scope.columns.len() == 0 and !plan.right_correlated and plan.on != null and (right_is_table or left_is_table) {
    var right_exprs: List[ast.Expr] = []
    var right_progs: List[fast_expr.FilterProgram] = []
    var left_exprs: List[ast.Expr] = []
    var left_progs: List[fast_expr.FilterProgram] = []
    for conjunct in split_and_conjuncts(plan.on ?? ast.Literal(value.SqlNull)) {
      var placed = false
      if right_is_table {
        let rprog = single_leaf_filter(conjunct, plan.right_scope)
        if rprog != null {
          right_exprs += [conjunct]
          right_progs += [rprog ?? empty_filter_program()]
          placed = true
        }
      }
      if !placed and left_is_table {
        let lprog = single_leaf_filter(conjunct, plan.left_scope)
        if lprog != null {
          left_exprs += [conjunct]
          left_progs += [lprog ?? empty_filter_program()]
        }
      }
    }
    if right_progs.len() > 0 {
      new_right = match new_right {
        PlanTable(info) => PlanTable(with_leaf_filters(info, right_progs, leaf_probe(ctx, info, right_exprs, plan.right_scope))),
        other => other,
      }
    }
    if left_progs.len() > 0 {
      new_left = match new_left {
        PlanTable(info) => PlanTable(with_leaf_filters(info, left_progs, leaf_probe(ctx, info, left_exprs, plan.left_scope))),
        other => other,
      }
    }
  }
  JoinPlan(kind: plan.kind, layout: plan.layout, left: new_left, right: new_right, left_scope: plan.left_scope, right_scope: plan.right_scope, left_env: plan.left_env, on_env: plan.on_env, on: plan.on, using_scope: plan.using_scope, using_expr: plan.using_expr, right_correlated: plan.right_correlated, keys: plan.keys)
}

stream plan_table_rows(info: TableSourcePlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
    let probe_opt = info.probe
    let row_map = make_row_map(info.table)
    if info.table.root_page == 0 {
      let items = fts_write.content_rows(runtime.snapshot, info.table.name, runtime.limits)?
      for item in items {
        if info.seek_rowid != null and item.rowid != (info.seek_rowid ?? 0) { continue }
        var source_values = item.values
        source_values += [value.SqlInt(item.rowid)]
        yield source_values
      }
    } else if info.seek_rowid != null {
      let target = info.seek_rowid ?? 0
      let found = table_tree.seek(runtime.snapshot, info.table.root_page, target, runtime.max_payload)?
      if found != null {
        let item = found ?? table_tree.TableRow(rowid: target, record: b"")
        let mapped_row = record_fast.decode_row_mapped(item.record, row_map.alias, row_map.real_flags, row_map.all_needed, row_map.width, item.rowid, !row_map.without_rowid)?
        if mapped_row.len() > 0 {
          yield mapped_row
        } else {
          let raw = decode_table_record(item.record, info.table.root_page)?
          var slow = map_table_row(info.table, raw, item.rowid)?
          if !info.table.body.without_rowid { slow += [value.SqlInt(item.rowid)] }
          yield slow
        }
      }
    } else if probe_opt != null {
      let probed = probe_candidates(probe_opt, runtime, 1024)?
      let candidates = probed.rowids
      let candidate_count = candidates.len()
      if probed.overflow {
        let direction = info.direction
        for item in table_tree.scan(runtime.snapshot, info.table.root_page, direction, info.start_rowid, runtime.max_payload) {
          let mapped_row = record_fast.decode_row_mapped(item.record, row_map.alias, row_map.real_flags, row_map.all_needed, row_map.width, item.rowid, true)?
          if mapped_row.len() > 0 {
            yield mapped_row
          } else {
            yield map_source_row(info.table, decode_table_record(item.record, info.table.root_page)?, item.rowid)?
          }
        }
      } else if candidate_count > 48 {
        let root = info.table.root_page
        match info.direction {
          tree.Forward => {
            let start = candidates[0]
            let last = candidates[candidate_count - 1]
            var pos = 0
            for item in table_tree.scan(runtime.snapshot, root, tree.Forward, start, runtime.max_payload) {
              if item.rowid > last { break }
              while pos < candidate_count and candidates[pos] < item.rowid { pos += 1 }
              if pos < candidate_count and candidates[pos] == item.rowid {
                let mapped_row = record_fast.decode_row_mapped(item.record, row_map.alias, row_map.real_flags, row_map.all_needed, row_map.width, item.rowid, true)?
                if mapped_row.len() > 0 { yield mapped_row } else { yield map_source_row(info.table, decode_table_record(item.record, root)?, item.rowid)? }
                pos += 1
              }
            }
          },
          else => {
            let start = candidates[candidate_count - 1]
            let first_rowid = candidates[0]
            var pos = candidate_count - 1
            for item in table_tree.scan(runtime.snapshot, root, tree.Backward, start, runtime.max_payload) {
              if item.rowid < first_rowid { break }
              while pos >= 0 and candidates[pos] > item.rowid { pos -= 1 }
              if pos >= 0 and candidates[pos] == item.rowid {
                let mapped_row = record_fast.decode_row_mapped(item.record, row_map.alias, row_map.real_flags, row_map.all_needed, row_map.width, item.rowid, true)?
                if mapped_row.len() > 0 { yield mapped_row } else { yield map_source_row(info.table, decode_table_record(item.record, root)?, item.rowid)? }
                pos -= 1
              }
            }
          },
        }
      } else {
        match info.direction {
          tree.Forward => {
            for rowid in candidates {
              let found = table_tree.seek(runtime.snapshot, info.table.root_page, rowid, runtime.max_payload)?
              if found != null {
                let item = found ?? table_tree.TableRow(rowid: rowid, record: b"")
                let mapped_row = record_fast.decode_row_mapped(item.record, row_map.alias, row_map.real_flags, row_map.all_needed, row_map.width, item.rowid, true)?
                if mapped_row.len() > 0 { yield mapped_row } else { yield map_source_row(info.table, decode_table_record(item.record, info.table.root_page)?, item.rowid)? }
              }
            }
          },
          else => {
            var position = candidate_count
            while position > 0 {
              position -= 1
              let rowid = candidates[position]
              let found = table_tree.seek(runtime.snapshot, info.table.root_page, rowid, runtime.max_payload)?
              if found != null {
                let item = found ?? table_tree.TableRow(rowid: rowid, record: b"")
                let mapped_row = record_fast.decode_row_mapped(item.record, row_map.alias, row_map.real_flags, row_map.all_needed, row_map.width, item.rowid, true)?
                if mapped_row.len() > 0 { yield mapped_row } else { yield map_source_row(info.table, decode_table_record(item.record, info.table.root_page)?, item.rowid)? }
              }
            }
          },
        }
      }
    } else if info.table.body.without_rowid {
      for row in catalog.scan_rows(runtime.snapshot, info.table, runtime.max_payload) {
        yield row.values
      }
    } else {
      let direction = info.direction
      for item in table_tree.scan(runtime.snapshot, info.table.root_page, direction, info.start_rowid, runtime.max_payload) {
        let end_opt = info.end_rowid
        if end_opt != null {
          let end_value = end_opt ?? 0
          let past = match direction {
            tree.Forward => item.rowid > end_value,
            else => item.rowid < end_value,
          }
          if past { break }
        }
        let mapped = record_fast.decode_row_mapped(item.record, row_map.alias, row_map.real_flags, row_map.all_needed, row_map.width, item.rowid, true)?
        if mapped.len() > 0 {
          yield mapped
        } else {
          let raw = decode_table_record(item.record, info.table.root_page)?
          yield map_source_row(info.table, raw, item.rowid)?
        }
      }
    }

}

stream source_plan_rows(sp: SourcePlan, runtime: SourceRuntime, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  match sp {
    PlanNone => {
      let empty: List[value.Value] = []
      yield empty
    },
    PlanTable(info) => {
      if info.filters.len() == 0 {
        for row in plan_table_rows(info, runtime) {
          yield row
        }
      } else {
        for row in plan_table_rows(info, runtime) {
          if leaf_filters_pass(info.filters, row) {
            yield row
          }
        }
      }
    },
    PlanSystem => {
      if runtime.snapshot.page_count >= 1 {
        for item in table_tree.scan(runtime.snapshot, 1, tree.Forward, null, runtime.max_payload) {
          let raw = decode_table_record(item.record, 1)?
          var source_values: List[value.Value] = []
          var index = 0
          while index < 5 {
            let cell = if index < raw.len() { raw[index] } else { value.SqlNull }
            source_values += [cell]
            index += 1
          }
          source_values += [value.SqlInt(item.rowid)]
          yield source_values
        }
      }
    },
    PlanSystemTemp => {
      let temp_opt = runtime.temp_snapshot
      if temp_opt != null {
        let temp_snapshot = temp_opt ?? runtime.snapshot
        if temp_snapshot.page_count >= 1 {
          for item in table_tree.scan(temp_snapshot, 1, tree.Forward, null, runtime.max_payload) {
            let raw = decode_table_record(item.record, 1)?
            var source_values: List[value.Value] = []
            var index = 0
            while index < 5 {
              let cell = if index < raw.len() { raw[index] } else { value.SqlNull }
              source_values += [cell]
              index += 1
            }
            source_values += [value.SqlInt(item.rowid)]
            yield source_values
          }
        }
      }
    },
    PlanView(inner) => {
      for row in execute_plan(inner, [], [], null) {
        yield row
      }
    },
    PlanSubquery(inner) => {
      for row in execute_plan(inner, runtime.outer_scopes, runtime.outer_rows, null) {
        yield row
      }
    },
    PlanWorking => {
      let working = runtime.working_row
      if working != null {
        yield working
      }
    },
    PlanCteRecursion(info) => {
      for row in recursive_cte_rows(info, runtime) {
        yield row
      }
    },
    PlanFunction(info) => {
      for row in function_rows(info, runtime, outer_scopes, outer_rows) {
        yield row
      }
    },
    PlanJoin(info) => {
      let chain_opt = build_join_chain(info)
      if chain_opt == null {
        let plan = info
        let layout = plan.layout
        let null_left = null_values(plan.left_scope.columns.len())
        let null_right = null_values(plan.right_scope.columns.len())
        let is_right = match plan.kind {
          ast.RightJoin => true,
          else => false,
        }
        let is_left = match plan.kind {
          ast.LeftJoin => true,
          else => false,
        }
        let is_full = match plan.kind {
          ast.FullJoin => true,
          else => false,
        }
        var on_fast: fast_expr.FExpr? = null
        if plan.on != null {
          on_fast = fast_expr.compile(plan.on ?? ast.Literal(value.SqlNull), plan.on_env.scopes + runtime.outer_scopes, subquery_bindings(runtime.subqueries))
        }
        var using_fast: fast_expr.FExpr? = null
        if plan.using_expr != null {
          using_fast = fast_expr.compile(plan.using_expr ?? ast.Literal(value.SqlNull), [plan.using_scope] + runtime.outer_scopes, subquery_bindings(runtime.subqueries))
        }
        if is_right or is_full {
          var right_rows: List[List[value.Value]] = []
          for right_row in source_plan_rows(plan.right, runtime, [], []) {
            let _ = check_join_capacity(right_rows.len(), runtime.limits)?
            right_rows += [right_row]
          }
          var buckets: Map[IndexBucket] = {}
          if plan.keys.len() > 0 {
            var right_index = 0
            while right_index < right_rows.len() {
              let right_key = join_row_key(plan.keys, false, right_rows[right_index], runtime.parameters)
              if right_key != null {
                let key_text = right_key ?? ""
                match buckets.get(key_text) {
                  Ok(existing) => { buckets[key_text] = [right_index] + existing },
                  Err(_) => { buckets[key_text] = [right_index] },
                }
              }
              right_index += 1
            }
          }
          var right_matched: Map[Bool] = {}
          for left_row in source_plan_rows(plan.left, runtime, [], []) {
            var left_matched = false
            var index = 0
            if plan.keys.len() > 0 {
              let left_key = join_row_key(plan.keys, true, left_row, runtime.parameters)
              if left_key != null {
                match buckets.get(left_key ?? "") {
                  Ok(chain) => {
                    var pos = chain.len() - 1
                    while pos >= 0 {
                      let right_index = chain[pos]
                      let right_row = right_rows[right_index]
                      let combined = join_layout.build_row(layout, left_row, right_row)
                      let matched = join_candidate_matches_fast(plan, runtime, left_row, right_row, combined, on_fast, using_fast)?
                      if matched {
                        left_matched = true
                        right_matched[f"{right_index}"] = true
                        yield combined
                      }
                      pos -= 1
                    }
                  },
                  Err(_) => {},
                }
              }
            } else {
              while index < right_rows.len() {
                let right_row = right_rows[index]
                let combined = join_layout.build_row(layout, left_row, right_row)
                let matched = join_candidate_matches_fast(plan, runtime, left_row, right_row, combined, on_fast, using_fast)?
                if matched {
                  left_matched = true
                  right_matched[f"{index}"] = true
                  yield combined
                }
                index += 1
              }
            }
            if !left_matched and is_full {
              let combined = join_layout.build_row(layout, left_row, null_right)
              yield combined
            }
          }
          var index = 0
          while index < right_rows.len() {
            let was_matched = right_matched.get(f"{index}") ?? false
            if !was_matched {
              let combined = join_layout.build_row(layout, null_left, right_rows[index])
              yield combined
            }
            index += 1
          }
        } else if plan.right_correlated {
          for left_row in source_plan_rows(plan.left, runtime, [], []) {
            var matched = false
            let context_rows = env_split_rows(plan.left_env, left_row)
            for right_row in source_plan_rows(plan.right, runtime, plan.left_env.scopes, context_rows) {
              let combined = join_layout.build_row(layout, left_row, right_row)
              let holds = join_candidate_matches_fast(plan, runtime, left_row, right_row, combined, on_fast, using_fast)?
              if holds {
                matched = true
                yield combined
              }
            }
            if !matched and is_left {
              let combined = join_layout.build_row(layout, left_row, null_right)
              yield combined
            }
          }
        } else {
          var right_rows: List[List[value.Value]] = []
          for right_row in source_plan_rows(plan.right, runtime, [], []) {
            let _ = check_join_capacity(right_rows.len(), runtime.limits)?
            right_rows += [right_row]
          }
          if plan.keys.len() > 0 {
            var buckets: Map[IndexBucket] = {}
            var right_index = 0
            while right_index < right_rows.len() {
              let right_key = join_row_key(plan.keys, false, right_rows[right_index], runtime.parameters)
              if right_key != null {
                let key_text = right_key ?? ""
                match buckets.get(key_text) {
                  Ok(existing) => { buckets[key_text] = [right_index] + existing },
                  Err(_) => { buckets[key_text] = [right_index] },
                }
              }
              right_index += 1
            }
            for left_row in source_plan_rows(plan.left, runtime, [], []) {
              var matched = false
              let left_key = join_row_key(plan.keys, true, left_row, runtime.parameters)
              if left_key != null {
                match buckets.get(left_key ?? "") {
                  Ok(chain) => {
                    var pos = chain.len() - 1
                    while pos >= 0 {
                      let right_row = right_rows[chain[pos]]
                      let combined = join_layout.build_row(layout, left_row, right_row)
                      let holds = join_candidate_matches_fast(plan, runtime, left_row, right_row, combined, on_fast, using_fast)?
                      if holds {
                        matched = true
                        yield combined
                      }
                      pos -= 1
                    }
                  },
                  Err(_) => {},
                }
              }
              if !matched and is_left {
                let combined = join_layout.build_row(layout, left_row, null_right)
                yield combined
              }
            }
          } else {
            for left_row in source_plan_rows(plan.left, runtime, [], []) {
              var matched = false
              var index = 0
              while index < right_rows.len() {
                let right_row = right_rows[index]
                let combined = join_layout.build_row(layout, left_row, right_row)
                let holds = join_candidate_matches_fast(plan, runtime, left_row, right_row, combined, on_fast, using_fast)?
                if holds {
                  matched = true
                  yield combined
                }
                index += 1
              }
              if !matched and is_left {
                let combined = join_layout.build_row(layout, left_row, null_right)
                yield combined
              }
            }
          }
        }
      } else {
        let chain = chain_opt
        let reorder_opt = try_build_reorder(chain)
        if reorder_opt != null {
          let reorder_plan = reorder_opt ?? ReorderPlan(order: [], steps: [], leaf_filters: [], leaf_sources: [], leaf_count: 0)
          for row in reordered_chain_rows(reorder_plan, runtime) {
            yield row
          }
        } else {
        let steps = chain.steps
        let step_count = steps.len()
        var right_rows_all: List[List[List[value.Value]]] = []
        var buckets_all: List[Map[IndexBucket]] = []
        var has_keys_all: List[Bool] = []
        var keys_all: List[List[JoinKeyPlan]] = []
        var on_all: List[fast_expr.FExpr?] = []
        var fill = 0
        while fill < step_count {
          right_rows_all += [[]]
          buckets_all += [{}]
          has_keys_all += [false]
          keys_all += [[]]
          on_all += [null]
          fill += 1
        }
        var rev = step_count - 1
        while rev >= 0 {
          let step = steps[rev]
          var right_rows: List[List[value.Value]] = []
          for right_row in source_plan_rows(step.right, runtime, [], []) {
            let _ = check_join_capacity(right_rows.len(), runtime.limits)?
            right_rows += [right_row]
          }
          right_rows_all[rev] = right_rows
          keys_all[rev] = step.keys
          if step.keys.len() > 0 {
            has_keys_all[rev] = true
            var buckets: Map[IndexBucket] = {}
            var right_index = 0
            while right_index < right_rows.len() {
              let right_key = join_row_key(step.keys, false, right_rows[right_index], runtime.parameters)
              if right_key != null {
                let key_text = right_key ?? ""
                match buckets.get(key_text) {
                  Ok(existing) => { buckets[key_text] = [right_index] + existing },
                  Err(_) => { buckets[key_text] = [right_index] },
                }
              }
              right_index += 1
            }
            buckets_all[rev] = buckets
          }
          if step.on != null {
            on_all[rev] = fast_expr.compile(step.on ?? ast.Literal(value.SqlNull), step.on_env.scopes + runtime.outer_scopes, subquery_bindings(runtime.subqueries))
          }
          rev -= 1
        }
        var step_pos: List[Int] = []
        var step_chain: List[List[Int]] = []
        var step_left: List[List[value.Value]] = []
        var init_count = 0
        while init_count < step_count {
          step_pos += [0]
          step_chain += [[]]
          step_left += [[]]
          init_count += 1
        }
        for base_row in source_plan_rows(chain.base, runtime, [], []) {
          step_left[0] = base_row
          let first = chain_start(has_keys_all[0], keys_all[0], buckets_all[0], base_row, runtime.parameters)
          step_pos[0] = first.pos
          step_chain[0] = first.chain
          if has_keys_all[0] and first.pos < 0 { continue }
          var depth = 1
          while depth > 0 {
            let level = depth - 1
            var found = false
            var matched_row: List[value.Value] = []
            while !found {
              var has_candidate = false
              var right_index = 0
              if has_keys_all[level] {
                let pos = step_pos[level]
                if pos >= 0 {
                  has_candidate = true
                  right_index = step_chain[level][pos]
                  step_pos[level] = pos - 1
                }
              } else {
                let pos = step_pos[level]
                if pos < right_rows_all[level].len() {
                  has_candidate = true
                  right_index = pos
                  step_pos[level] = pos + 1
                }
              }
              if !has_candidate { break }
              let right_row = right_rows_all[level][right_index]
              let combined = step_left[level] + right_row
              var holds = true
              let fast_on_opt = on_all[level]
              if fast_on_opt != null {
                let fast_on = fast_on_opt ?? fast_expr.FLiteral(value.SqlNull)
                if fast_expr.eval_truth(fast_on, [combined] + runtime.outer_rows, runtime.parameters) != value.IsTrue {
                  holds = false
                }
              } else if steps[level].on != null {
                let generic_holds = join_candidate_matches_fast(steps[level], runtime, step_left[level], right_row, combined, null, null)?
                holds = generic_holds
              }
              if holds {
                found = true
                matched_row = combined
              }
            }
            if !found {
              depth -= 1
            } else if depth == step_count {
              yield matched_row
            } else {
              let next_level = depth
              let next_start = chain_start(has_keys_all[next_level], keys_all[next_level], buckets_all[next_level], matched_row, runtime.parameters)
              step_pos[next_level] = next_start.pos
              step_chain[next_level] = next_start.chain
              step_left[next_level] = matched_row
              if !has_keys_all[next_level] or next_start.pos >= 0 {
                depth += 1
              }
            }
          }
        }
        }
      }
    },
  }
}

stream source_rows(plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  for row in source_plan_rows(plan.source, runtime, [], []) {
    yield row
  }
}

proc fast_filter_expr(plan: QueryPlan, runtime: SourceRuntime) -> fast_expr.FExpr? {
  let filter_opt = plan.filter
  if filter_opt == null {
    let none: fast_expr.FExpr? = null
    return none
  }
  fast_expr.compile(filter_opt ?? ast.Literal(value.SqlNull), plan.source_env.scopes + runtime.outer_scopes, subquery_bindings(runtime.subqueries))
}

proc project_row(row: List[value.Value], plan: QueryPlan, runtime: SourceRuntime, items: List[ProjItem], fast_opt: fast_expr.FExpr?, outer_empty: Bool, has_group_key: Bool, has_generic: Bool, has_fast_proj: Bool) -> Result[List[value.Value], failure.DbError] {
  let filter_opt = plan.filter
  var have_split = false
  var split_rows: List[List[value.Value]] = []
  var eval_rows: List[List[value.Value]] = []
  if filter_opt != null {
    if fast_opt != null {
      split_rows = env_split_rows(plan.source_env, row)
      eval_rows = if outer_empty { split_rows } else { split_rows + runtime.outer_rows }
      have_split = true
      if fast_expr.eval_truth(fast_opt ?? fast_expr.FLiteral(value.SqlNull), eval_rows, plan.parameters) != value.IsTrue {
        return Ok([])
      }
    } else {
      let local_split = env_split_rows(plan.source_env, row)
      let env = plan_env(plan.source_env.scopes, local_split, plan.parameters, runtime)
      let result = evaluate_expr_scalar(filter_opt ?? ast.Literal(value.SqlNull), env, runtime)?
      if arithmetic.truth_of(result) != value.IsTrue {
        return Ok([])
      }
    }
  }
  if has_group_key {
    var output: List[value.Value] = []
    for item in plan.output {
      output += [evaluate_output(item, row, plan, runtime)?]
    }
    return Ok(output)
  }
  if !have_split and (has_generic or has_fast_proj) {
    split_rows = env_split_rows(plan.source_env, row)
    eval_rows = if outer_empty { split_rows } else { split_rows + runtime.outer_rows }
    have_split = true
  }
  var output: List[value.Value] = []
  if has_generic {
    let env = plan_env(plan.source_env.scopes, split_rows, plan.parameters, runtime)
    for item in items {
      match item {
        ProjColumn(index) => output += [row[index]],
        ProjFast(expr) => output += [fast_expr.eval(expr, eval_rows, plan.parameters)],
        ProjGeneric(expr) => output += [evaluate_expr_scalar(expr, env, runtime)?],
        else => {},
      }
    }
  } else if has_fast_proj {
    for item in items {
      match item {
        ProjColumn(index) => output += [row[index]],
        ProjFast(expr) => output += [fast_expr.eval(expr, eval_rows, plan.parameters)],
        else => {},
      }
    }
  } else {
    for item in items {
      match item {
        ProjColumn(index) => output += [row[index]],
        else => {},
      }
    }
  }
  Ok(output)
}

proc decode_short_row(record: Bytes, row_map: RowMap, needed_flags: List[Bool], want_rowid: Bool, rowid: Int, table: schema.Table, root: Int) -> Result[List[value.Value], failure.DbError] {
  let raw = decode_table_record(record, root)?
  let full = map_source_row(table, raw, rowid)?
  if full.len() < row_map.width {
    return Ok(full)
  }
  var out: List[value.Value] = []
  var index = 0
  while index < row_map.width {
    if needed_flags[index] { out += [full[index]] }
    index += 1
  }
  if want_rowid {
    if full.len() > row_map.width { out += [full[row_map.width]] } else { out += [value.SqlInt(rowid)] }
  }
  Ok(out)
}

stream table_scan_rows(info: TableSourcePlan, row_map: RowMap, needed_flags: List[Bool], want_rowid: Bool, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  let root = info.table.root_page
  let plan = record_fast.row_plan(row_map.alias, row_map.real_flags, needed_flags, row_map.width)
  if info.probe != null {
    let probe = info.probe
    let probed = probe_candidates(probe, runtime, 1024)?
    let candidates = probed.rowids
    let candidate_count = candidates.len()
    if probed.overflow {
      for item in table_tree.scan(runtime.snapshot, root, info.direction, info.start_rowid, runtime.max_payload) {
        let decoded = record_fast.decode_row_plan(item.record, plan, row_map.width, item.rowid, true, want_rowid)?
        if decoded.short {
          let source_values = decode_short_row(item.record, row_map, needed_flags, want_rowid, item.rowid, info.table, root)?
          yield source_values
        } else {
          yield decoded.values
        }
      }
    } else if candidate_count > 48 {
      match info.direction {
        tree.Forward => {
          let start = candidates[0]
          let last = candidates[candidate_count - 1]
          var pos = 0
          for item in table_tree.scan(runtime.snapshot, root, tree.Forward, start, runtime.max_payload) {
            if item.rowid > last { break }
            while pos < candidate_count and candidates[pos] < item.rowid { pos += 1 }
            if pos < candidate_count and candidates[pos] == item.rowid {
              let decoded = record_fast.decode_row_plan(item.record, plan, row_map.width, item.rowid, true, want_rowid)?
              if decoded.short {
                let source_values = decode_short_row(item.record, row_map, needed_flags, want_rowid, item.rowid, info.table, root)?
                yield source_values
              } else {
                yield decoded.values
              }
              pos += 1
            }
          }
        },
        else => {
          let start = candidates[candidate_count - 1]
          let first_rowid = candidates[0]
          var pos = candidate_count - 1
          for item in table_tree.scan(runtime.snapshot, root, tree.Backward, start, runtime.max_payload) {
            if item.rowid < first_rowid { break }
            while pos >= 0 and candidates[pos] > item.rowid { pos -= 1 }
            if pos >= 0 and candidates[pos] == item.rowid {
              let decoded = record_fast.decode_row_plan(item.record, plan, row_map.width, item.rowid, true, want_rowid)?
              if decoded.short {
                let source_values = decode_short_row(item.record, row_map, needed_flags, want_rowid, item.rowid, info.table, root)?
                yield source_values
              } else {
                yield decoded.values
              }
              pos -= 1
            }
          }
        },
      }
    } else {
      match info.direction {
        tree.Forward => {
          for rowid in candidates {
            let found = table_tree.seek(runtime.snapshot, root, rowid, runtime.max_payload)?
            if found != null {
              let item = found ?? table_tree.TableRow(rowid: rowid, record: b"")
              let decoded = record_fast.decode_row_plan(item.record, plan, row_map.width, item.rowid, true, want_rowid)?
              if decoded.short {
                let source_values = decode_short_row(item.record, row_map, needed_flags, want_rowid, item.rowid, info.table, root)?
                yield source_values
              } else {
                yield decoded.values
              }
            }
          }
        },
        else => {
          var position = candidate_count
          while position > 0 {
            position -= 1
            let rowid = candidates[position]
            let found = table_tree.seek(runtime.snapshot, root, rowid, runtime.max_payload)?
            if found != null {
              let item = found ?? table_tree.TableRow(rowid: rowid, record: b"")
              let decoded = record_fast.decode_row_plan(item.record, plan, row_map.width, item.rowid, true, want_rowid)?
              if decoded.short {
                let source_values = decode_short_row(item.record, row_map, needed_flags, want_rowid, item.rowid, info.table, root)?
                yield source_values
              } else {
                yield decoded.values
              }
            }
          }
        },
      }
    }
  } else {
    for item in table_tree.scan(runtime.snapshot, root, info.direction, info.start_rowid, runtime.max_payload) {
      let end_opt = info.end_rowid
      if end_opt != null {
        let end_value = end_opt ?? 0
        let past = match info.direction {
          tree.Forward => item.rowid > end_value,
          else => item.rowid < end_value,
        }
        if past { break }
      }
      let decoded = record_fast.decode_row_plan(item.record, plan, row_map.width, item.rowid, true, want_rowid)?
      if decoded.short {
        let source_values = decode_short_row(item.record, row_map, needed_flags, want_rowid, item.rowid, info.table, root)?
        yield source_values
      } else {
        yield decoded.values
      }
    }
  }
}

stream fused_projected_rows(plan: QueryPlan, runtime: SourceRuntime, offset: Int, limit: Int, gate_sort: Bool) -> Stream[List[value.Value]] {
  let items = compile_proj(plan, runtime)
  let has_group_key = proj_has_group_key(items)
  let has_generic = proj_has_generic(items)
  let fast_opt = fast_filter_expr(plan, runtime)
  var filter_prog: fast_expr.FilterProgram? = null
  var flat_opt: fast_expr.FlatExpr? = null
  if fast_opt != null {
    let filter_base = fast_opt ?? fast_expr.FLiteral(value.SqlNull)
    filter_prog = fast_expr.compile_filter(filter_base)
    if filter_prog == null {
      flat_opt = fast_expr.flatten(filter_base)
    }
  }
  let outer_empty = runtime.outer_rows.len() == 0
  var has_fast_proj = false
  for item in items {
    match item {
      ProjFast(_) => { has_fast_proj = true },
      else => {},
    }
  }
  var skip = if offset > 0 { offset } else { 0 }
  var remaining = limit
  var held = 0
  if filter_prog != null {
    let constant = fast_expr.filter_program_constant(filter_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0))
    if constant != null and (constant ?? 0) != 1 { remaining = 0 }
  }
  if remaining != 0 {
    let source = plan.source
    let direct = match source {
      PlanTable(info) => info.seek_rowid == null and !info.table.body.without_rowid and info.table.root_page != 0,
      else => false,
    }
    if direct {
      match source {
        PlanTable(info) => {
          let root = info.table.root_page
          let row_map = make_row_map(info.table)
          let single_row = plan.source_env.identity and outer_empty and !has_group_key and !has_generic and runtime.outer_scopes.len() == 0 and (plan.filter == null or fast_opt != null)
          var needed_flags = row_map.all_needed
          var want_rowid = true
          var position_map: List[Int] = []
          var active_prog: fast_expr.FilterProgram? = filter_prog
          if single_row {
            var select_ok = true
            var flags = false_flags(row_map.width)
            var need_hidden = false
            if filter_prog != null {
              for pos in fast_expr.filter_positions(filter_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0)) {
                if pos >= 0 and pos < row_map.width { flags[pos] = true } else if pos == row_map.width { need_hidden = true } else { select_ok = false }
              }
            } else if fast_opt != null {
              select_ok = false
            }
            for proj_item in items {
              match proj_item {
                ProjColumn(index) => {
                  if index >= 0 and index < row_map.width { flags[index] = true } else if index == row_map.width { need_hidden = true } else { select_ok = false }
                },
                ProjFast(expr) => {
                  let positions_opt = fast_expr.fexpr_positions(expr)
                  if positions_opt != null {
                    let positions_list = positions_opt ?? []
                    if positions_list.len() > 0 { select_ok = false }
                  } else { select_ok = false }
                },
                else => { select_ok = false },
              }
            }
            if select_ok {
              var map: List[Int] = []
              var map_index = 0
              while map_index <= row_map.width { map += [-1]; map_index += 1 }
              var compact_index = 0
              var col_index = 0
              while col_index < row_map.width {
                if flags[col_index] {
                  map[col_index] = compact_index
                  compact_index += 1
                }
                col_index += 1
              }
              if need_hidden {
                map[row_map.width] = compact_index
              }
              if filter_prog != null {
                let remapped = fast_expr.filter_remap(filter_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0), map)
                if remapped == null { select_ok = false } else { active_prog = remapped }
              }
              if select_ok {
                needed_flags = flags
                want_rowid = need_hidden
                position_map = map
              }
            }
            if !select_ok {
              var identity_map: List[Int] = []
              var identity_index = 0
              while identity_index <= row_map.width { identity_map += [identity_index]; identity_index += 1 }
              position_map = identity_map
              needed_flags = row_map.all_needed
              want_rowid = true
              active_prog = filter_prog
            }
          } else {
            var identity_map: List[Int] = []
            var identity_index = 0
            while identity_index <= row_map.width { identity_map += [identity_index]; identity_index += 1 }
            position_map = identity_map
          }
          var active_simple: fast_expr.SimpleFilter? = null
          var active_fast: fast_expr.FastProgram? = null
          if active_prog != null {
            let active_program = active_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0)
            active_simple = fast_expr.compile_simple_filter(active_program)
            if active_simple == null { active_fast = fast_expr.lower_program(active_program) }
          }
          var proj_index = -1
          var pair_index0 = -1
          var pair_index1 = -1
          var wide_positions = -1
          var wide0 = -1
          var wide1 = -1
          var wide2 = -1
          var wide3 = -1
          var wide4 = -1
          var wide5 = -1
          var wide6 = -1
          if items.len() == 1 {
            match items[0] {
              ProjColumn(index) => { proj_index = index },
              else => {},
            }
          } else if items.len() == 2 {
            match items[0] {
              ProjColumn(first) => match items[1] {
                ProjColumn(second) => { pair_index0 = first; pair_index1 = second },
                else => {},
              },
              else => {},
            }
          } else if items.len() >= 3 and items.len() <= 7 {
            var columns_only = true
            var mapped: List[Int] = []
            for item in items {
              match item {
                ProjColumn(index) => {
                  if index >= 0 and index <= row_map.width { mapped += [position_map[index]] } else { columns_only = false }
                },
                else => { columns_only = false },
              }
            }
            if columns_only and mapped.len() == items.len() {
              wide_positions = items.len()
              wide0 = mapped[0]
              wide1 = mapped[1]
              wide2 = mapped[2]
              if items.len() >= 4 { wide3 = mapped[3] }
              if items.len() >= 5 { wide4 = mapped[4] }
              if items.len() >= 6 { wide5 = mapped[5] }
              if items.len() >= 7 { wide6 = mapped[6] }
            }
          }
          let simple_on = active_simple != null
          let simple_prog = active_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0)
          let simple_filter = active_simple ?? fast_expr.SimpleFilter(kind: 9, col: 0, op: 1, ival: 0, ival2: 0, rval: 0.0, rval2: 0.0, negated: false, ivals: [], rvals: [])
          let fast_on = !simple_on and active_fast != null
          var fast_program = active_fast ?? fast_expr.empty_program()
          var sampling = fast_on and single_row
          var sample_rows: List[List[value.Value]] = []
          let flat_on = !simple_on and !fast_on and flat_opt != null
          let flat_expr = flat_opt ?? fast_expr.FlatExpr(nodes: [], root: 0)
          let single_expr = fast_opt ?? fast_expr.FLiteral(value.SqlNull)
          let single_on = !simple_on and !fast_on and !flat_on and fast_opt != null
          let proj_col = if proj_index >= 0 { position_map[proj_index] } else { -1 }
          let pair_col0 = if pair_index0 >= 0 { position_map[pair_index0] } else { -1 }
          let pair_col1 = if pair_index1 >= 0 { position_map[pair_index1] } else { -1 }
          for source_values in table_scan_rows(info, row_map, needed_flags, want_rowid, runtime) {
            if sampling {
              sample_rows += [source_values]
              if sample_rows.len() >= 16 {
                fast_program = fast_expr.reorder_program(fast_program, sample_rows)
                sampling = false
              }
            }
            var produced: List[value.Value] = []
            if single_row {
              var keep = true
              if simple_on {
                keep = fast_expr.eval_simple_filter(simple_filter, simple_prog, source_values) == value.IsTrue
              } else if fast_on {
                keep = fast_expr.eval_fast_keep(fast_program, source_values)
              } else if flat_on {
                keep = fast_expr.eval_flat_truth(flat_expr, source_values, plan.parameters) == value.IsTrue
              } else if single_on {
                keep = fast_expr.eval_truth_single(single_expr, source_values, plan.parameters) == value.IsTrue
              }
              if keep {
                if proj_col >= 0 {
                  produced = [source_values[proj_col]]
                } else if pair_col0 >= 0 {
                  produced = [source_values[pair_col0], source_values[pair_col1]]
                } else if wide_positions == 3 {
                  produced = [source_values[wide0], source_values[wide1], source_values[wide2]]
                } else if wide_positions == 4 {
                  produced = [source_values[wide0], source_values[wide1], source_values[wide2], source_values[wide3]]
                } else if wide_positions == 5 {
                  produced = [source_values[wide0], source_values[wide1], source_values[wide2], source_values[wide3], source_values[wide4]]
                } else if wide_positions == 6 {
                  produced = [source_values[wide0], source_values[wide1], source_values[wide2], source_values[wide3], source_values[wide4], source_values[wide5]]
                } else if wide_positions == 7 {
                  produced = [source_values[wide0], source_values[wide1], source_values[wide2], source_values[wide3], source_values[wide4], source_values[wide5], source_values[wide6]]
                } else {
                  for proj_item in items {
                    match proj_item {
                      ProjColumn(index) => produced += [source_values[position_map[index]]],
                      ProjFast(expr) => produced += [fast_expr.eval_single(expr, source_values, plan.parameters)],
                      else => {},
                    }
                  }
                }
              }
            } else {
              produced = project_row(source_values, plan, runtime, items, fast_opt, outer_empty, has_group_key, has_generic, has_fast_proj)?
            }
            if produced.len() == 0 { continue }
            if gate_sort {
              let _cap = sort.check_sort_capacity(held, plan.limits)?
              held += 1
            }
            if skip > 0 {
              skip -= 1
            } else if remaining < 0 {
              yield produced
            } else if remaining > 0 {
              yield produced
              remaining -= 1
              if remaining == 0 { break }
            }
          }
        },
        else => {},
      }
    } else {
      let single_row = plan.source_env.identity and outer_empty and !has_group_key and !has_generic and runtime.outer_scopes.len() == 0 and (plan.filter == null or fast_opt != null)
      var row_fast: fast_expr.FastProgram? = null
      if filter_prog != null {
        row_fast = fast_expr.lower_program(filter_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0))
      }
      for row in source_rows(plan, runtime) {
        var produced: List[value.Value] = []
        if single_row {
          var keep = true
          if row_fast != null {
            let fast = row_fast ?? fast_expr.empty_program()
            keep = fast_expr.eval_fast_program(fast, row) == value.IsTrue
          } else if flat_opt != null {
            keep = fast_expr.eval_flat_truth(flat_opt ?? fast_expr.FlatExpr(nodes: [], root: 0), row, plan.parameters) == value.IsTrue
          } else if fast_opt != null {
            keep = fast_expr.eval_truth_single(fast_opt ?? fast_expr.FLiteral(value.SqlNull), row, plan.parameters) == value.IsTrue
          }
          if keep {
            for proj_item in items {
              match proj_item {
                ProjColumn(index) => produced += [row[index]],
                ProjFast(expr) => produced += [fast_expr.eval_single(expr, row, plan.parameters)],
                else => {},
              }
            }
          }
        } else {
          produced = project_row(row, plan, runtime, items, fast_opt, outer_empty, has_group_key, has_generic, has_fast_proj)?
        }
        if produced.len() == 0 { continue }
        if gate_sort {
          let _cap = sort.check_sort_capacity(held, plan.limits)?
          held += 1
        }
        if skip > 0 {
          skip -= 1
        } else if remaining < 0 {
          yield produced
        } else if remaining > 0 {
          yield produced
          remaining -= 1
          if remaining == 0 { break }
        }
      }
    }
  }
}

stream fused_ordered_rows(plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  let items = compile_proj(plan, runtime)
  let key_items = compile_keys(plan, runtime)
  var only_columns = true
  for item in items {
    match item {
      ProjColumn(_) => {},
      else => { only_columns = false },
    }
  }
  var only_keys = true
  for key in key_items {
    match key {
      KeyOut(index) => {
        if index < 0 or index >= items.len() { only_keys = false }
      },
      else => { only_keys = false },
    }
  }
  var filter_prog: fast_expr.FilterProgram? = null
  var filter_ok = plan.filter == null
  if plan.filter != null {
    let compiled = fast_expr.compile(plan.filter ?? ast.Literal(value.SqlNull), plan.source_env.scopes + runtime.outer_scopes, subquery_bindings(runtime.subqueries))
    if compiled != null {
      let prog_opt = fast_expr.compile_filter(compiled ?? fast_expr.FLiteral(value.SqlNull))
      if prog_opt != null {
        filter_prog = prog_opt
        filter_ok = true
      }
    }
  }
  var source_ok = false
  match plan.source {
    PlanTable(info) => {
      if info.table.root_page != 0 and !info.table.body.without_rowid and info.seek_rowid == null and info.start_rowid == null and info.end_rowid == null {
        match info.direction {
          tree.Forward => { source_ok = true },
          else => {},
        }
      }
    },
    else => {},
  }
  if filter_prog != null {
    let constant = fast_expr.filter_program_constant(filter_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0))
    if constant != null and (constant ?? 0) != 1 { filter_ok = false }
  }
  let eligible = only_columns and only_keys and filter_ok and source_ok and plan.source_env.identity and runtime.outer_scopes.len() == 0 and runtime.outer_rows.len() == 0 and plan.sort_limit < 0 and plan.group == null and plan.windows.len() == 0 and !plan.distinct and plan.order_keys.len() > 0
  if !eligible {
    let filtered = filter_rows(source_rows(plan, runtime), plan, runtime)
    let extended = extended_rows(filtered, plan, runtime)
    let sorted = sort.sort_limit(extended, plan.sort_keys, plan.sort_limit, plan.limits)
    let stripped = strip_key_rows(sorted, plan.columns.len())
    yield @take_rows(stripped, plan.offset, plan.limit)
  } else {
    var collected: List[List[value.Value]] = []
    match plan.source {
      PlanTable(info) => {
        let row_map = make_row_map(info.table)
        var select_ok = true
        var flags = false_flags(row_map.width)
        var need_hidden = false
        if filter_prog != null {
          for pos in fast_expr.filter_positions(filter_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0)) {
            if pos >= 0 and pos < row_map.width { flags[pos] = true } else if pos == row_map.width { need_hidden = true } else { select_ok = false }
          }
        }
        for item in items {
          match item {
            ProjColumn(index) => {
              if index >= 0 and index < row_map.width { flags[index] = true } else if index == row_map.width { need_hidden = true } else { select_ok = false }
            },
            else => { select_ok = false },
          }
        }
        var needed_flags = row_map.all_needed
        var want_rowid = true
        var position_map: List[Int] = []
        var active_prog: fast_expr.FilterProgram? = filter_prog
        if select_ok {
          var map: List[Int] = []
          var map_index = 0
          while map_index <= row_map.width { map += [-1]; map_index += 1 }
          var compact_index = 0
          var col_index = 0
          while col_index < row_map.width {
            if flags[col_index] {
              map[col_index] = compact_index
              compact_index += 1
            }
            col_index += 1
          }
          if need_hidden { map[row_map.width] = compact_index }
          if filter_prog != null {
            let remapped = fast_expr.filter_remap(filter_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0), map)
            if remapped == null { select_ok = false } else { active_prog = remapped }
          }
          if select_ok {
            needed_flags = flags
            want_rowid = need_hidden
            position_map = map
          }
        }
        if !select_ok {
          var identity_map: List[Int] = []
          var identity_index = 0
          while identity_index <= row_map.width { identity_map += [identity_index]; identity_index += 1 }
          position_map = identity_map
          needed_flags = row_map.all_needed
          want_rowid = true
          active_prog = filter_prog
        }
        var active_simple: fast_expr.SimpleFilter? = null
        var active_fast: fast_expr.FastProgram? = null
        if active_prog != null {
          let active_program = active_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0)
          active_simple = fast_expr.compile_simple_filter(active_program)
          if active_simple == null { active_fast = fast_expr.lower_program(active_program) }
        }
        let simple_on = active_simple != null
        let simple_prog = active_prog ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0)
        let simple_filter = active_simple ?? fast_expr.SimpleFilter(kind: 9, col: 0, op: 1, ival: 0, ival2: 0, rval: 0.0, rval2: 0.0, negated: false, ivals: [], rvals: [])
        let fast_on = !simple_on and active_fast != null
        let fast_program = active_fast ?? fast_expr.empty_program()
        for source_values in table_scan_rows(info, row_map, needed_flags, want_rowid, runtime) {
          var keep = true
          if simple_on {
            keep = fast_expr.eval_simple_filter(simple_filter, simple_prog, source_values) == value.IsTrue
          } else if fast_on {
            keep = fast_expr.eval_fast_keep(fast_program, source_values)
          }
          if !keep { continue }
          var output: List[value.Value] = []
          for proj_item in items {
            match proj_item {
              ProjColumn(index) => output += [source_values[position_map[index]]],
              else => {},
            }
          }
          var extended = output
          for key_item in key_items {
            match key_item {
              KeyOut(index) => extended += [output[index]],
              else => {},
            }
          }
          let _cap = sort.check_sort_capacity(collected.len(), plan.limits)?
          collected += [extended]
        }
      },
      else => {},
    }
    let ordered = sort.sort_prepared_rows(collected, plan.sort_keys)
    let width = plan.columns.len()
    var skip = if plan.offset > 0 { plan.offset } else { 0 }
    var remaining = plan.limit
    if remaining != 0 {
      for row in ordered {
        if skip > 0 {
          skip -= 1
        } else if remaining < 0 {
          yield row[..width]
        } else if remaining > 0 {
          yield row[..width]
          remaining -= 1
          if remaining == 0 { break }
        }
      }
    }
  }
}

stream filter_rows(rows: Stream[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  if plan.filter == null {
    for row in rows {
      yield row
    }
  } else {
    let filter_expr = plan.filter ?? ast.Literal(value.SqlNull)
    let compiled = fast_expr.compile(filter_expr, plan.source_env.scopes + runtime.outer_scopes, subquery_bindings(runtime.subqueries))
    if compiled != null {
      if runtime.outer_rows.len() == 0 and runtime.outer_scopes.len() == 0 and plan.source_env.identity and plan.source_env.scopes.len() == 1 {
        let filter_base = compiled ?? fast_expr.FLiteral(value.SqlNull)
        let prog_opt = fast_expr.compile_filter(filter_base)
        if prog_opt != null {
          let prog = prog_opt ?? fast_expr.FilterProgram(steps: [], metas: [], nodes: [], root: 0)
          let constant = fast_expr.filter_program_constant(prog)
          if constant == null or (constant ?? 0) == 1 {
            let fast = fast_expr.lower_program(prog)
            for row in rows {
              if fast_expr.eval_fast_keep(fast, row) {
                yield row
              }
            }
          }
        } else {
          let flat = fast_expr.flatten(filter_base)
          for row in rows {
            if fast_expr.eval_flat_truth(flat, row, plan.parameters) == value.IsTrue {
              yield row
            }
          }
        }
      } else if runtime.outer_rows.len() == 0 {
        for row in rows {
          let eval_rows = env_split_rows(plan.source_env, row)
          if fast_expr.eval_truth(compiled, eval_rows, plan.parameters) == value.IsTrue {
            yield row
          }
        }
      } else {
        for row in rows {
          let split_rows = env_split_rows(plan.source_env, row)
          let eval_rows = split_rows + runtime.outer_rows
          if fast_expr.eval_truth(compiled, eval_rows, plan.parameters) == value.IsTrue {
            yield row
          }
        }
      }
    } else {
      for row in rows {
        let split_rows = env_split_rows(plan.source_env, row)
        let env = plan_env(plan.source_env.scopes, split_rows, plan.parameters, runtime)
        let result = evaluate_expr_scalar(filter_expr, env, runtime)?
        if arithmetic.truth_of(result) == value.IsTrue {
          yield row
        }
      }
    }
  }
}

proc evaluate_output(item: OutputItem, source_row: List[value.Value], plan: QueryPlan, runtime: SourceRuntime) -> Result[value.Value, failure.DbError] {
  match item.source {
    OutputColumn(index) => Ok(source_row[index]),
    OutputCompute(expr) => {
      let env_rows = env_split_rows(plan.source_env, source_row)
      let env = plan_env(plan.source_env.scopes, env_rows, plan.parameters, runtime)
      evaluate_expr_scalar(expr, env, runtime)
    },
    OutputGroupKey(_) => Err(failure.DbError.Mismatch(message: "group key outside a grouped query")),
  }
}

pure compile_proj(plan: QueryPlan, runtime: SourceRuntime) -> List[ProjItem] {
  let scopes = plan.source_env.scopes + runtime.outer_scopes
  var items: List[ProjItem] = []
  for item in plan.output {
    match item.source {
      OutputColumn(index) => items += [ProjColumn(index)],
      OutputCompute(expr) => {
        var direct = -1
        if plan.source_env.identity {
          match expr {
            ast.Column(reference) => {
              match resolve_column_ref(reference, [plan.source_env.scopes[0]]) {
                Ok(found) => match found {
                  ColumnFound(depth, position, _) => if depth == 0 { direct = position },
                  else => {},
                },
                Err(_) => {},
              }
            },
            else => {},
          }
        }
        if direct >= 0 {
          items += [ProjColumn(direct)]
        } else {
          let compiled = fast_expr.compile(expr, scopes, subquery_bindings(runtime.subqueries))
          if compiled != null {
            items += [ProjFast(compiled)]
          } else {
            items += [ProjGeneric(expr)]
          }
        }
      },
      OutputGroupKey(index) => items += [ProjGroupKey(index)],
    }
  }
  items
}


pure proj_has_group_key(items: List[ProjItem]) -> Bool {
  for item in items {
    match item {
      ProjGroupKey(_) => return true,
      else => {},
    }
  }
  false
}

pure proj_has_generic(items: List[ProjItem]) -> Bool {
  for item in items {
    match item {
      ProjGeneric(_) => return true,
      else => {},
    }
  }
  false
}

stream project_rows(rows: Stream[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  let items = compile_proj(plan, runtime)
  if proj_has_group_key(items) {
    for row in rows {
      var output: List[value.Value] = []
      for item in plan.output {
        output += [evaluate_output(item, row, plan, runtime)?]
      }
      yield output
    }
  } else if proj_has_generic(items) {
    for row in rows {
      let split_rows = env_split_rows(plan.source_env, row)
      let eval_rows = split_rows + runtime.outer_rows
      let env = plan_env(plan.source_env.scopes, split_rows, plan.parameters, runtime)
      var output: List[value.Value] = []
      for item in items {
        match item {
          ProjColumn(index) => output += [row[index]],
          ProjFast(expr) => output += [fast_expr.eval(expr, eval_rows, plan.parameters)],
          ProjGeneric(expr) => output += [evaluate_expr_scalar(expr, env, runtime)?],
          else => {},
        }
      }
      yield output
    }
  } else {
    var has_fast = false
    for item in items {
      match item {
        ProjFast(_) => { has_fast = true },
        else => {},
      }
    }
    if !has_fast {
      for row in rows {
        var output: List[value.Value] = []
        for item in items {
          match item {
            ProjColumn(index) => output += [row[index]],
            else => {},
          }
        }
        yield output
      }
    } else if runtime.outer_rows.len() == 0 {
      for row in rows {
        let eval_rows = env_split_rows(plan.source_env, row)
        var output: List[value.Value] = []
        for item in items {
          match item {
            ProjColumn(index) => output += [row[index]],
            ProjFast(expr) => output += [fast_expr.eval(expr, eval_rows, plan.parameters)],
            else => {},
          }
        }
        yield output
      }
    } else {
      for row in rows {
        let split_rows = env_split_rows(plan.source_env, row)
        let eval_rows = split_rows + runtime.outer_rows
        var output: List[value.Value] = []
        for item in items {
          match item {
            ProjColumn(index) => output += [row[index]],
            ProjFast(expr) => output += [fast_expr.eval(expr, eval_rows, plan.parameters)],
            else => {},
          }
        }
        yield output
      }
    }
  }
}

proc evaluate_order_key(key: OrderKeyPlan, output: List[value.Value], source_row: List[value.Value], plan: QueryPlan, runtime: SourceRuntime) -> Result[value.Value, failure.DbError] {
  match key.source {
    OrderOutput(index) => Ok(output[index]),
    OrderExpression(expr) => {
      let split_rows = env_split_rows(plan.source_env, source_row)
      let env = plan_env(plan.source_env.scopes, split_rows, plan.parameters, runtime)
      evaluate_expr_scalar(expr, env, runtime)
    },
  }
}

pure compile_keys(plan: QueryPlan, runtime: SourceRuntime) -> List[KeyItem] {
  let scopes = plan.source_env.scopes + runtime.outer_scopes
  var keys: List[KeyItem] = []
  for key in plan.order_keys {
    match key.source {
      OrderOutput(index) => keys += [KeyOut(index)],
      OrderExpression(expr) => {
        let compiled = fast_expr.compile(expr, scopes, subquery_bindings(runtime.subqueries))
        if compiled != null {
          keys += [KeyFast(compiled)]
        } else {
          keys += [KeyGen(expr)]
        }
      },
    }
  }
  keys
}


pure key_list_has_generic(keys: List[KeyItem]) -> Bool {
  for key in keys {
    match key {
      KeyGen(_) => return true,
      else => {},
    }
  }
  false
}

stream extended_rows(rows: Stream[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  let items = compile_proj(plan, runtime)
  let keys = compile_keys(plan, runtime)
  if proj_has_group_key(items) {
    for row in rows {
      var output: List[value.Value] = []
      for item in plan.output {
        output += [evaluate_output(item, row, plan, runtime)?]
      }
      var extended = output
      for key in plan.order_keys {
        extended += [evaluate_order_key(key, output, row, plan, runtime)?]
      }
      yield extended
    }
  } else if plan.source_env.identity and runtime.outer_scopes.len() == 0 and runtime.outer_rows.len() == 0 and !proj_has_generic(items) and !key_list_has_generic(keys) {
    for row in rows {
      var output: List[value.Value] = []
      for item in items {
        match item {
          ProjColumn(index) => output += [row[index]],
          ProjFast(expr) => output += [fast_expr.eval_single(expr, row, plan.parameters)],
          else => {},
        }
      }
      var extended = output
      for key in keys {
        match key {
          KeyOut(index) => extended += [output[index]],
          KeyFast(expr) => extended += [fast_expr.eval_single(expr, row, plan.parameters)],
          else => {},
        }
      }
      yield extended
    }
  } else if proj_has_generic(items) or key_list_has_generic(keys) {
    for row in rows {
      let split_rows = env_split_rows(plan.source_env, row)
      let eval_rows = split_rows + runtime.outer_rows
      let env = plan_env(plan.source_env.scopes, split_rows, plan.parameters, runtime)
      var output: List[value.Value] = []
      for item in items {
        match item {
          ProjColumn(index) => output += [row[index]],
          ProjFast(expr) => output += [fast_expr.eval(expr, eval_rows, plan.parameters)],
          ProjGeneric(expr) => output += [evaluate_expr_scalar(expr, env, runtime)?],
          else => {},
        }
      }
      var extended = output
      for key in keys {
        match key {
          KeyOut(index) => extended += [output[index]],
          KeyFast(expr) => extended += [fast_expr.eval(expr, eval_rows, plan.parameters)],
          KeyGen(expr) => extended += [evaluate_expr_scalar(expr, env, runtime)?],
        }
      }
      yield extended
    }
  } else {
    for row in rows {
      let split_rows = env_split_rows(plan.source_env, row)
      let eval_rows = split_rows + runtime.outer_rows
      var output: List[value.Value] = []
      for item in items {
        match item {
          ProjColumn(index) => output += [row[index]],
          ProjFast(expr) => output += [fast_expr.eval(expr, eval_rows, plan.parameters)],
          else => {},
        }
      }
      var extended = output
      for key in keys {
        match key {
          KeyOut(index) => extended += [output[index]],
          KeyFast(expr) => extended += [fast_expr.eval(expr, eval_rows, plan.parameters)],
          else => {},
        }
      }
      yield extended
    }
  }
}

pure check_distinct_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"distinct would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

stream distinct_extended_rows(rows: Stream[List[value.Value]], width: Int, collations: List[value.Collation], limits: transaction.Limits) -> Stream[List[value.Value]] {
  var seen: Map[Bool] = {}
  var held = 0
  for row in rows {
    let prefix = row[..width]
    let key = sort.row_key(prefix, collations)
    match seen.get(key) {
      Ok(_) => {},
      Err(_) => {
        let _ = check_distinct_capacity(held, limits)?
        seen[key] = true
        held += 1
        yield row
      },
    }
  }
}

stream strip_key_rows(rows: Stream[List[value.Value]], width: Int) -> Stream[List[value.Value]] {
  for row in rows {
    yield row[..width]
  }
}

stream take_rows(rows: Stream[List[value.Value]], offset: Int, limit: Int) -> Stream[List[value.Value]] {
  var skip = if offset > 0 { offset } else { 0 }
  var remaining = limit
  if remaining != 0 {
    for row in rows {
      if skip > 0 {
        skip -= 1
      } else if remaining < 0 {
        yield row
      } else if remaining > 0 {
        yield row
        remaining -= 1
        if remaining == 0 { break }
      }
    }
  }
}

pure column_collations(plan: QueryPlan) -> List[value.Collation] {
  var collations: List[value.Collation] = []
  for column in plan.columns {
    collations += [column.collation]
  }
  collations
}

pure extended_parameters(plan: QueryPlan, values: List[value.Value]) -> List[value.Value] {
  var out: List[value.Value] = []
  var index = 0
  while index < plan.parameters.len() {
    out += [plan.parameters[index]]
    index += 1
  }
  let base = plan.parameter_base
  while out.len() < base - 1 {
    out += [value.SqlNull]
  }
  for item in values { out += [item] }
  out
}

pure window_parameters(plan: QueryPlan, group_values: List[value.Value], window_values: List[value.Value]) -> List[value.Value] {
  var out: List[value.Value] = []
  var index = 0
  while index < plan.parameters.len() {
    out += [plan.parameters[index]]
    index += 1
  }
  let base = if plan.window_base > 0 { plan.window_base } else { plan.parameter_base }
  while out.len() < base - 1 {
    out += [value.SqlNull]
  }
  for item in window_values { out += [item] }
  for item in group_values { out += [item] }
  out
}

pure check_window_collect_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"window would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

stream window_rows_of(rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  for row in rows {
    yield row
  }
}

stream sort_window_input(rows: List[List[value.Value]], keys: List[sort.SortKey], limits: transaction.Limits) -> Stream[List[value.Value]] {
  if keys.len() == 0 {
    for row in rows {
      yield row
    }
  } else {
    for row in sort.sort(window_rows_of(rows), keys, limits) {
      yield row
    }
  }
}

type WindowPassInput = {input: List[List[value.Value]], sort_keys: List[sort.SortKey], op_spec: window_ops.WindowSpec, op_call: window_ops.WindowCall, input_width: Int, has_keys: Bool}

pure window_key_order(left: value.Value, right: value.Value, spec: sort.SortKey) -> Int {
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

pure compare_window_key_rows(left: List[value.Value], right: List[value.Value], specs: List[sort.SortKey]) -> Int {
  var index = 0
  while index < specs.len() {
    let order = window_key_order(left[index], right[index], specs[index])
    if order != 0 { return order }
    index += 1
  }
  0
}

pure merge_window_indices(left: List[Int], right: List[Int], key_rows: List[List[value.Value]], specs: List[sort.SortKey]) -> List[Int] {
  var merged: List[Int] = []
  var i = 0
  var j = 0
  while i < left.len() and j < right.len() {
    if compare_window_key_rows(key_rows[left[i]], key_rows[right[j]], specs) <= 0 {
      merged += [left[i]]
      i += 1
    } else {
      merged += [right[j]]
      j += 1
    }
  }
  while i < left.len() {
    merged += [left[i]]
    i += 1
  }
  while j < right.len() {
    merged += [right[j]]
    j += 1
  }
  merged
}

pure stable_window_order(indices: List[Int], key_rows: List[List[value.Value]], specs: List[sort.SortKey]) -> List[Int] {
  if indices.len() <= 1 { return indices }
  let middle = indices.len() / 2
  let left = stable_window_order(indices[..middle], key_rows, specs)
  let right = stable_window_order(indices[middle..], key_rows, specs)
  merge_window_indices(left, right, key_rows, specs)
}

proc compute_window_results(records: List[List[value.Value]], group_values_in: List[List[value.Value]], grouped: Bool, plan: QueryPlan, runtime: SourceRuntime) -> Result[WindowResult, failure.DbError] {
  let count = records.len()
  var envs: List[relation.Env] = []
  var record_index = 0
  while record_index < count {
    var selected_group: List[value.Value] = []
    if grouped { selected_group = group_values_in[record_index] }
    let parameters = if grouped { extended_parameters(plan, selected_group) } else { plan.parameters }
    let split_rows = env_split_rows(plan.source_env, records[record_index])
    envs += [plan_env(plan.source_env.scopes, split_rows, parameters, runtime)]
    record_index += 1
  }
  var pass_inputs: List[WindowPassInput] = []
  var pass_key_rows: List[List[List[value.Value]]] = []
  var combined_specs: List[sort.SortKey] = []
  var combined_key_count = 0
  var pass_index = 0
  while pass_index < plan.windows.len() {
    let pass = plan.windows[pass_index]
    let part_count = pass.partitions.len()
    let order_count = pass.orders.len()
    let arg_count = pass.call.args.len()
    let has_filter = pass.call.filter != null
    let arg_base = 1 + part_count + order_count
    var arg_columns: List[Int] = []
    var arg_index = 0
    while arg_index < arg_count {
      arg_columns += [arg_base + arg_index]
      arg_index += 1
    }
    var filter_column: Int? = null
    if has_filter {
      let column: Int? = arg_base + arg_count
      filter_column = column
    }
    let op_call = window_ops.WindowCall(kind: pass.call.kind, args: arg_columns, collation: pass.call.collation, filter: filter_column)
    var partitions: List[window_ops.PartitionKey] = []
    var sort_keys: List[sort.SortKey] = []
    var part_index = 0
    while part_index < part_count {
      let collation = pass.partitions[part_index].collation
      partitions += [window_ops.PartitionKey(column: 1 + part_index, collation: collation)]
      sort_keys += [sort.SortKey(column: 1 + part_index, collation: collation, direction: sort.Ascending, nulls: sort.NullsFirst)]
      combined_specs += [sort.SortKey(column: combined_key_count + part_index, collation: collation, direction: sort.Ascending, nulls: sort.NullsFirst)]
      part_index += 1
    }
    var order_keys: List[sort.SortKey] = []
    var order_index = 0
    while order_index < order_count {
      let spec = pass.orders[order_index]
      let key = sort.SortKey(column: 1 + part_count + order_index, collation: spec.collation, direction: spec.direction, nulls: spec.nulls)
      order_keys += [key]
      sort_keys += [key]
      combined_specs += [sort.SortKey(column: combined_key_count + part_count + order_index, collation: spec.collation, direction: spec.direction, nulls: spec.nulls)]
      order_index += 1
    }
    let key_count = part_count + order_count
    combined_key_count += key_count
    let input_width = 1 + part_count + order_count + arg_count + (if has_filter { 1 } else { 0 })
    var window_input: List[List[value.Value]] = []
    var key_rows: List[List[value.Value]] = []
    var row_index = 0
    while row_index < count {
      let environment = envs[row_index]
      var window_row: List[value.Value] = [value.SqlInt(row_index)]
      var row_keys: List[value.Value] = []
      var pi = 0
      while pi < part_count {
        let evaluated = evaluate_expr_scalar(pass.partitions[pi].expr, environment, runtime)?
        window_row += [evaluated]
        row_keys += [evaluated]
        pi += 1
      }
      var oi = 0
      while oi < order_count {
        let evaluated = evaluate_expr_scalar(pass.orders[oi].expr, environment, runtime)?
        window_row += [evaluated]
        row_keys += [evaluated]
        oi += 1
      }
      var ai = 0
      while ai < arg_count {
        window_row += [evaluate_expr_scalar(pass.call.args[ai], environment, runtime)?]
        ai += 1
      }
      if has_filter {
        window_row += [evaluate_expr_scalar(pass.call.filter ?? ast.Literal(value.SqlNull), environment, runtime)?]
      }
      window_input += [window_row]
      key_rows += [row_keys]
      row_index += 1
    }
    let op_spec = window_ops.WindowSpec(partition_by: partitions, order_by: order_keys, frame: pass.frame)
    pass_inputs += [WindowPassInput(input: window_input, sort_keys: sort_keys, op_spec: op_spec, op_call: op_call, input_width: input_width, has_keys: key_count > 0)]
    pass_key_rows += [key_rows]
    pass_index += 1
  }
  var output_order: List[Int] = []
  if combined_key_count > 0 and count > 0 {
    var combined_rows: List[List[value.Value]] = []
    var combined_index = 0
    while combined_index < count {
      var combined: List[value.Value] = []
      var pass_position = 0
      while pass_position < pass_key_rows.len() {
        for item in pass_key_rows[pass_position][combined_index] {
          combined += [item]
        }
        pass_position += 1
      }
      combined_rows += [combined]
      combined_index += 1
    }
    var indices: List[Int] = []
    var index = 0
    while index < count {
      indices += [index]
      index += 1
    }
    output_order = stable_window_order(indices, combined_rows, combined_specs)
  }
  var per_pass: List[List[value.Value]] = []
  var pass_position = 0
  while pass_position < pass_inputs.len() {
    let current = pass_inputs[pass_position]
    var fed: List[List[value.Value]] = current.input
    if output_order.len() == count {
      var reordered: List[List[value.Value]] = []
      for item in output_order {
        reordered += [current.input[item]]
      }
      fed = reordered
    }
    var by_row: Map[value.Value] = {}
    let attempt = try {
      for out_row in window_ops.window(sort_window_input(fed, current.sort_keys, plan.limits), current.op_spec, [current.op_call], plan.limits) {
        let id = match out_row[0] {
          value.SqlInt(integer) => integer,
          else => 0,
        }
        if current.input_width < out_row.len() {
          by_row[f"{id}"] = out_row[current.input_width]
        }
      }
      Ok(())
    }
    match attempt {
      Ok(_) => (),
      Err(error) => return Err(to_db_error(error)),
    }
    var ordered: List[value.Value] = []
    var fill_index = 0
    while fill_index < count {
      ordered += [by_row.get(f"{fill_index}") ?? value.SqlNull]
      fill_index += 1
    }
    per_pass += [ordered]
    pass_position += 1
  }
  var result_rows: List[List[value.Value]] = []
  var row_position = 0
  while row_position < count {
    var values: List[value.Value] = []
    var pass_position = 0
    while pass_position < per_pass.len() {
      values += [per_pass[pass_position][row_position]]
      pass_position += 1
    }
    result_rows += [values]
    row_position += 1
  }
  Ok(WindowResult(order: output_order, values: result_rows))
}

proc window_output_value(item: OutputItem, source_row: List[value.Value], environment: relation.Env, runtime: SourceRuntime) -> Result[value.Value, failure.DbError] {
  match item.source {
    OutputColumn(index) => Ok(source_row[index]),
    OutputCompute(expr) => evaluate_expr_scalar(expr, environment, runtime),
    OutputGroupKey(_) => Err(failure.DbError.Mismatch(message: "group key outside a grouped query")),
  }
}

proc grouped_output_value(item: OutputItem, result: grouping.GroupResult, environment: relation.Env, runtime: SourceRuntime) -> Result[value.Value, failure.DbError] {
  match item.source {
    OutputColumn(index) => Ok(result.source_row[index]),
    OutputCompute(expr) => evaluate_expr_scalar(expr, environment, runtime),
    OutputGroupKey(index) => Ok(result.keys[index]),
  }
}

proc window_order_value(key: OrderKeyPlan, output: List[value.Value], environment: relation.Env, runtime: SourceRuntime) -> Result[value.Value, failure.DbError] {
  match key.source {
    OrderOutput(index) => Ok(output[index]),
    OrderExpression(expr) => evaluate_expr_scalar(expr, environment, runtime),
  }
}

stream window_projected_rows(records: List[List[value.Value]], window_values: List[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  var index = 0
  while index < records.len() {
    let parameters = window_parameters(plan, [], window_values[index])
    let split_rows = env_split_rows(plan.source_env, records[index])
    let environment = plan_env(plan.source_env.scopes, split_rows, parameters, runtime)
    var output: List[value.Value] = []
    for item in plan.output {
      output += [window_output_value(item, records[index], environment, runtime)?]
    }
    yield output
    index += 1
  }
}

stream window_extended_rows(records: List[List[value.Value]], window_values: List[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  var index = 0
  while index < records.len() {
    let parameters = window_parameters(plan, [], window_values[index])
    let split_rows = env_split_rows(plan.source_env, records[index])
    let environment = plan_env(plan.source_env.scopes, split_rows, parameters, runtime)
    var output: List[value.Value] = []
    for item in plan.output {
      output += [window_output_value(item, records[index], environment, runtime)?]
    }
    var extended = output
    for key in plan.order_keys {
      extended += [window_order_value(key, output, environment, runtime)?]
    }
    yield extended
    index += 1
  }
}

pure group_key_key(values: List[value.Value], keys: List[grouping.GroupKeyPlan]) -> Str {
  var out = ""
  var index = 0
  while index < keys.len() {
    if index > 0 { out += "|" }
    let value_item = if index < values.len() { values[index] } else { value.SqlNull }
    out += sort.value_key(value_item, keys[index].collation)
    index += 1
  }
  out
}

pure is_null_item(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true,
    value.SqlReal(real_value) => number.real_is_nan(real_value),
    else => false,
  }
}

pure compare_order_value(left: value.Value, right: value.Value, spec: grouping.OrderSpec) -> Int {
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

pure compare_order_rows(left: List[value.Value], right: List[value.Value], specs: List[grouping.OrderSpec]) -> Int {
  var index = 0
  while index < specs.len() {
    let order = compare_order_value(left[index], right[index], specs[index])
    if order != 0 { return order }
    index += 1
  }
  0
}

pure merge_order_rows(left: List[List[value.Value]], right: List[List[value.Value]], specs: List[grouping.OrderSpec]) -> List[List[value.Value]] {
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

pure order_rows_stable(rows: List[List[value.Value]], specs: List[grouping.OrderSpec]) -> List[List[value.Value]] {
  if rows.len() <= 1 { return rows }
  let middle = rows.len() / 2
  let left = order_rows_stable(rows[..middle], specs)
  let right = order_rows_stable(rows[middle..], specs)
  merge_order_rows(left, right, specs)
}

pure plan_has_needcoll(plan: grouping.GroupPlan) -> Bool {
  for item in plan.aggregates {
    if item.is_minmax { return true }
  }
  false
}

pure plan_has_unfiltered_minmax(plan: grouping.GroupPlan) -> Bool {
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

proc start_runners(plan: grouping.GroupPlan) -> Result[List[Runner], failure.DbError] {
  var runners: List[Runner] = []
  for ap in plan.aggregates {
    match aggregate.start(ap.call.name, ap.call.args.len()) {
      Err(error_value) => return Err(error_value),
      Ok(state_value) => {
        if state_value != null {
          runners += [Runner(plan: ap, state: state_value, seen: {}, pending: [], best: value.SqlNull, has_best: false)]
        } else {
          return Err(failure.DbError.Mismatch(message: "aggregate lookup returned no state"))
        }
      },
    }
  }
  Ok(runners)
}

proc step_group_row(group_in: GroupAccum, source_row: List[value.Value], environment: relation.Env, use_first_row_flag: Bool, plan: grouping.GroupPlan, runtime: SourceRuntime, buffered_in: Int) -> Result[StepResult, failure.DbError] {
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
      let filter_value = evaluate_expr_scalar(ap.filter ?? ast.Literal(value.SqlNull), environment, runtime)?
      let passes = match arithmetic.truth_of(filter_value) { value.IsTrue => true, else => false }
      if !passes { should_step = false }
    }
    if should_step {
      var arg_operands: List[relation.Operand] = []
      var arg_values: List[value.Value] = []
      for arg in ap.args {
        let evaluated = eval_query_expr(arg, environment, runtime)?
        if !evaluated.single {
          return Err(failure.DbError.Sql(message: "row value misused"))
        }
        let field = if evaluated.fields.len() > 0 { evaluated.fields[0] } else { plain_field(value.SqlNull, value.NoAffinity) }
        let operand = qfield_operand(field)?
        arg_operands += [operand]
        arg_values += [operand.value]
      }
      if ap.distinct {
        let distinct_key = sort.row_key(arg_values, ap.distinct_collations)
        match seen.get(distinct_key) {
          Ok(_) => { should_step = false },
          Err(_) => {
            let _ = check_buffer_capacity(buffered, runtime.limits)?
            buffered += 1
            seen[distinct_key] = true
          },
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
            let key_value = evaluate_expr_scalar(spec.expr, environment, runtime)?
            keys += [key_value]
          }
          let _ = check_buffer_capacity(buffered, runtime.limits)?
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

proc finalize_group(group: GroupAccum, plan: grouping.GroupPlan, limits: transaction.Limits) -> Result[grouping.GroupResult, failure.DbError] {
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
          operands += [relation.Operand(value: flat[position], affinity: value.NoAffinity, collation: null, explicit: false, json: false)]
          position += 1
        }
        state = aggregate.step(state, operands)?
      }
    }
    let finished = aggregate.finish(state)?
    values += [finished]
    index += 1
  }
  Ok(grouping.GroupResult(source_row: group.source_row, keys: group.keys, values: values))
}

pure shape_width(shape: grouping.EnvShape) -> Int {
  var width = 0
  for scope in shape.scopes { width += scope.columns.len() }
  width
}

pure split_row(shape: grouping.EnvShape, row: List[value.Value]) -> List[List[value.Value]] {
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

pure missing_aggregate_state() -> Result[Unit, failure.DbError] {
  Err(failure.DbError.Mismatch(message: "aggregate lookup returned no state"))
}

enum FastAggKind { FastAggCount, FastAggMinMax, FastAggGeneric }
type FastAggregate = {kind: FastAggKind, name: Str, arity: Int, arg: fast_expr.FExpr?, collation: value.Collation, is_max: Bool}

proc build_fast_aggregates(plan: grouping.GroupPlan, shape: grouping.EnvShape, runtime: SourceRuntime) -> Result[List[FastAggregate]?, failure.DbError] {
  let scopes = shape.scopes + runtime.outer_scopes
  var out: List[FastAggregate] = []
  for ap in plan.aggregates {
    if ap.distinct or ap.filter != null or ap.order_by.len() > 0 {
      let none: List[FastAggregate]? = null
      return Ok(none)
    }
    let lower = ascii_fold(ap.call.name)
    if lower == "count" {
      if ap.args.len() == 0 {
        out += [FastAggregate(kind: FastAggCount, name: ap.call.name, arity: 0, arg: null, collation: value.Binary, is_max: false)]
      } else if ap.args.len() == 1 {
        let compiled = fast_expr.compile(ap.args[0], scopes, subquery_bindings(runtime.subqueries))
        if compiled == null {
          let none: List[FastAggregate]? = null
          return Ok(none)
        }
        let arg_expr = compiled
        out += [FastAggregate(kind: FastAggCount, name: ap.call.name, arity: 1, arg: arg_expr, collation: value.Binary, is_max: false)]
      } else {
        let none: List[FastAggregate]? = null
        return Ok(none)
      }
    } else if lower == "sum" or lower == "total" or lower == "avg" {
      if ap.args.len() != 1 {
        let none: List[FastAggregate]? = null
        return Ok(none)
      }
      let compiled = fast_expr.compile(ap.args[0], scopes, subquery_bindings(runtime.subqueries))
      if compiled == null {
        let none: List[FastAggregate]? = null
        return Ok(none)
      }
      let arg_expr = compiled
      out += [FastAggregate(kind: FastAggGeneric, name: ap.call.name, arity: 1, arg: arg_expr, collation: value.Binary, is_max: false)]
    } else if lower == "min" or lower == "max" {
      if ap.args.len() != 1 {
        let none: List[FastAggregate]? = null
        return Ok(none)
      }
      let compiled = fast_expr.compile(ap.args[0], scopes, subquery_bindings(runtime.subqueries))
      if compiled == null {
        let none: List[FastAggregate]? = null
        return Ok(none)
      }
      var collation = value.Binary
      match result_collation(ap.args[0], scopes) {
        Ok(kind) => { collation = kind },
        Err(_) => {
          let none: List[FastAggregate]? = null
          return Ok(none)
        },
      }
      let arg_expr = compiled
      out += [FastAggregate(kind: FastAggMinMax, name: ap.call.name, arity: 1, arg: arg_expr, collation: collation, is_max: lower == "max")]
    } else {
      let none: List[FastAggregate]? = null
      return Ok(none)
    }
  }
  let present: List[FastAggregate]? = out
  Ok(present)
}

stream group_rows(rows: Stream[List[value.Value]], plan: grouping.GroupPlan, shape: grouping.EnvShape, runtime: SourceRuntime) -> Stream[grouping.GroupResult] {
  var groups: Map[GroupAccum] = {}
  var order: List[Str] = []
  var buffered = 0
  let source_width = shape_width(shape)
  let use_first_row_flag = if plan.keys.len() > 0 { true } else { !plan_has_unfiltered_minmax(plan) }
  let fast_specs_opt = build_fast_aggregates(plan, shape, runtime)?
  if shape.identity and plan.keys.len() == 0 and runtime.outer_scopes.len() == 0 and runtime.outer_rows.len() == 0 and fast_specs_opt != null {
    let specs = fast_specs_opt ?? []
    var states: List[aggregate.AggregateState] = []
    for spec in specs {
      let state_opt = aggregate.start(spec.name, spec.arity)?
      if state_opt != null {
        states += [state_opt]
      } else {
        missing_aggregate_state()?
      }
    }
    var any_minmax = false
    var bests: List[value.Value] = []
    var has_bests: List[Bool] = []
    for spec in specs {
      if spec.kind == FastAggMinMax { any_minmax = true }
      bests += [value.SqlNull]
      has_bests += [false]
    }
    var source_row = null_values(source_width)
    var seen_any = false
    for row in rows {
      var next_states: List[aggregate.AggregateState] = []
      var reg_hit = false
      var index = 0
      while index < specs.len() {
        let spec = specs[index]
        if spec.kind == FastAggMinMax {
          let arg_expr = spec.arg ?? fast_expr.FLiteral(value.SqlNull)
          let candidate = normalized_value(fast_expr.eval_single(arg_expr, row, runtime.parameters))
          var skip = false
          match candidate {
            value.SqlNull => {
              if has_bests[index] { skip = true } else { skip = false }
            },
            else => {
              if !has_bests[index] {
                has_bests[index] = true
                bests[index] = candidate
                skip = false
              } else {
                let previous = bests[index]
                let order = value_compare.compare_values(previous, candidate, spec.collation)
                let better = if spec.is_max { order < 0 } else { order > 0 }
                if better {
                  bests[index] = candidate
                  skip = false
                } else {
                  skip = true
                }
              }
            },
          }
          reg_hit = skip
          next_states += [states[index]]
        } else {
          var operands: List[relation.Operand] = []
          if spec.arity == 1 {
            let arg_expr = spec.arg ?? fast_expr.FLiteral(value.SqlNull)
            let value_eval = fast_expr.eval_single(arg_expr, row, runtime.parameters)
            operands += [relation.Operand(value: value_eval, affinity: value.NoAffinity, collation: null, explicit: false, json: false)]
          }
          let stepped = aggregate.step(states[index], operands)?
          next_states += [stepped]
        }
        index += 1
      }
      states = next_states
      if any_minmax {
        if !reg_hit { source_row = row }
      } else if !seen_any {
        source_row = row
      }
      seen_any = true
    }
    var result_values: List[value.Value] = []
    var result_index = 0
    while result_index < specs.len() {
      if specs[result_index].kind == FastAggMinMax {
        if has_bests[result_index] {
          result_values += [bests[result_index]]
        } else {
          result_values += [value.SqlNull]
        }
      } else {
        result_values += [aggregate.finish(states[result_index])?]
      }
      result_index += 1
    }
    yield grouping.GroupResult(source_row: source_row, keys: [], values: result_values)
  } else {
  for row in rows {
    let split = split_row(shape, row)
    let environment = plan_env(shape.scopes, split, runtime.parameters, runtime)
    var key_values: List[value.Value] = []
    for key in plan.keys {
      match key.source {
        grouping.GroupKeyColumn(index) => { key_values += [row[index]] },
        grouping.GroupKeyExpr(expr) => {
          let item = evaluate_expr_scalar(expr, environment, runtime)?
          key_values += [item]
        },
      }
    }
    let key_string = group_key_key(key_values, plan.keys)
    match groups.get(key_string) {
      Ok(current) => {
        let stepped = step_group_row(current, row, environment, use_first_row_flag, plan, runtime, buffered)?
        buffered = stepped.buffered
        groups[key_string] = stepped.group
      },
      Err(_) => {
        let _ = check_group_capacity(order.len(), runtime.limits)?
        let started = start_runners(plan)?
        let fresh = GroupAccum(keys: key_values, source_row: null_values(source_width), row_count: 0, reg_hit: false, runners: started)
        let stepped = step_group_row(fresh, row, environment, use_first_row_flag, plan, runtime, buffered)?
        buffered = stepped.buffered
        groups[key_string] = stepped.group
        order += [key_string]
      },
    }
  }
  if order.len() == 0 and plan.keys.len() == 0 {
    let started = start_runners(plan)?
    groups[""] = GroupAccum(keys: [], source_row: null_values(source_width), row_count: 0, reg_hit: false, runners: started)
    order += [""]
  }
  for key_string in order {
    match groups.get(key_string) {
      Ok(group) => {
        let finished = finalize_group(group, plan, runtime.limits)?
        yield finished
      },
      Err(_) => {},
    }
  }
  }
}

pure normalized_value(item: value.Value) -> value.Value {
  match item {
    value.SqlReal(real_value) => if number.real_is_nan(real_value) { value.SqlNull } else { item },
    else => item,
  }
}

stream grouped_window_extended_rows(rows: Stream[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  let group_plan = plan.group ?? grouping.GroupPlan(keys: [], aggregates: [])
  let shape = grouping.EnvShape(scopes: plan.source_env.scopes, groups: plan.source_env.groups, identity: plan.source_env.identity)
  var groups: List[grouping.GroupResult] = []
  for result in group_rows(rows, group_plan, shape, runtime) {
    if plan.having != null {
      let group_parameters = extended_parameters(plan, result.values)
      let split_rows = env_split_rows(plan.source_env, result.source_row)
      let environment = plan_env(plan.source_env.scopes, split_rows, group_parameters, runtime)
      let having_operand = evaluate_expr_scalar(plan.having ?? ast.Literal(value.SqlNull), environment, runtime)?
      if arithmetic.truth_of(having_operand) != value.IsTrue {
        continue
      }
    }
    groups += [result]
  }
  var records: List[List[value.Value]] = []
  var group_values: List[List[value.Value]] = []
  for result in groups {
    records += [result.source_row]
    group_values += [result.values]
  }
  let window_results = compute_window_results(records, group_values, true, plan, runtime)?
  let window_order = window_results.order
  var index = 0
  while index < groups.len() {
    let source_index = if window_order.len() > index { window_order[index] } else { index }
    let result = groups[source_index]
    let parameters = window_parameters(plan, result.values, window_results.values[source_index])
    let split_rows = env_split_rows(plan.source_env, result.source_row)
    let environment = plan_env(plan.source_env.scopes, split_rows, parameters, runtime)
    var output_values: List[value.Value] = []
    for item in plan.output {
      output_values += [grouped_output_value(item, result, environment, runtime)?]
    }
    var extended = output_values
    for key in plan.order_keys {
      extended += [window_order_value(key, output_values, environment, runtime)?]
    }
    yield extended
    index += 1
  }
}

stream grouped_extended_rows(rows: Stream[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  let group_plan = plan.group ?? grouping.GroupPlan(keys: [], aggregates: [])
  let shape = grouping.EnvShape(scopes: plan.source_env.scopes, groups: plan.source_env.groups, identity: plan.source_env.identity)
  for result in group_rows(rows, group_plan, shape, runtime) {
    let group_parameters = extended_parameters(plan, result.values)
    let split_rows = env_split_rows(plan.source_env, result.source_row)
    let environment = plan_env(plan.source_env.scopes, split_rows, group_parameters, runtime)
    if plan.having != null {
      let having_operand = evaluate_expr_scalar(plan.having ?? ast.Literal(value.SqlNull), environment, runtime)?
      if arithmetic.truth_of(having_operand) != value.IsTrue {
        continue
      }
    }
    var output_values: List[value.Value] = []
    for item in plan.output {
      match item.source {
        OutputColumn(index) => output_values += [result.source_row[index]],
        OutputCompute(expr) => {
          let operand = evaluate_expr_scalar(expr, environment, runtime)?
          output_values += [operand]
        },
        OutputGroupKey(index) => output_values += [result.keys[index]],
      }
    }
    var extended = output_values
    for key in plan.order_keys {
      match key.source {
        OrderOutput(index) => extended += [output_values[index]],
        OrderExpression(expr) => {
          let operand = evaluate_expr_scalar(expr, environment, runtime)?
          extended += [operand]
        },
      }
    }
    yield extended
  }
}

stream execute_values(plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  let rows = plan.values_rows ?? []
  let scope = empty_scope()
  for expr_row in rows {
    var values: List[value.Value] = []
    for expr in expr_row {
      let env = plan_env([scope], [[]], plan.parameters, runtime)
      let operand = evaluate_expr_scalar(expr, env, runtime)?
      values += [operand]
    }
    yield values
  }
}

pure compound_term_plans(members: List[CompoundMember]) -> List[QueryPlan] {
  var out: List[QueryPlan] = []
  for member in members {
    match member {
      CompoundRoot(plan) => out += [plan],
      CompoundNext(_, plan) => out += [plan],
    }
  }
  out
}

pure compound_term_ops(members: List[CompoundMember]) -> List[ast.CompoundOp] {
  var out: List[ast.CompoundOp] = []
  for member in members {
    match member {
      CompoundNext(op, _) => out += [op],
      else => {},
    }
  }
  out
}

stream compound_chain(terms: List[QueryPlan], ops: List[ast.CompoundOp], index: Int, collations: List[value.Collation], limits: transaction.Limits, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  if index == 0 {
    for row in execute_plan(terms[0], outer_scopes, outer_rows, null) {
      yield row
    }
  } else {
    let left = compound_chain(terms, ops, index - 1, collations, limits, outer_scopes, outer_rows)
    let right = execute_plan(terms[index], outer_scopes, outer_rows, null)
    let merged = match ops[index - 1] {
      ast.UnionAll => compound_ops.union_all(left, right, collations),
      ast.UnionDistinct => compound_ops.union(left, right, collations, limits),
      ast.Intersect => compound_ops.intersect(left, right, collations, limits),
      ast.Except => compound_ops.except(left, right, collations, limits),
    }
    for row in merged {
      yield row
    }
  }
}

stream compound_extended_rows(rows: Stream[List[value.Value]], keys: List[OrderKeyPlan]) -> Stream[List[value.Value]] {
  for row in rows {
    var extended = row
    for key in keys {
      match key.source {
        OrderOutput(index) => extended += [row[index]],
        OrderExpression(_) => {},
      }
    }
    yield extended
  }
}

proc execute_exists_plan(plan: QueryPlan, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Result[Bool, failure.DbError] {
  if plan.limit == 0 { return Ok(false) }
  if plan.compound_members != null {
    var found = false
    let attempt = try {
      for _row in plan_rows(plan, outer_scopes, outer_rows, null) {
        found = true
        break
      }
      Ok(())
    }
    match attempt {
      Ok(_) => { return Ok(found) },
      Err(error) => { return Err(to_db_error(error)) },
    }
  }
  if plan.values_rows != null {
    let rows = plan.values_rows ?? []
    var count = 0
    for row in rows {
      if count < plan.offset {
        count += 1
        continue
      }
      return Ok(true)
    }
    return Ok(false)
  }
  let runtime = runtime_of(plan, outer_scopes, outer_rows, null)
  let filtered = filter_rows(source_rows(plan, runtime), plan, runtime)
  var skip = plan.offset
  var found = false
  if plan.group != null {
    let group_plan = plan.group ?? grouping.GroupPlan(keys: [], aggregates: [])
    let shape = grouping.EnvShape(scopes: plan.source_env.scopes, groups: plan.source_env.groups, identity: plan.source_env.identity)
    let sink: Stream[List[value.Value]] = filtered
    let attempt = try {
      for result in group_rows(sink, group_plan, shape, runtime) {
        var pass = true
        if plan.having != null {
          let group_parameters = extended_parameters(plan, result.values)
          let split_rows = env_split_rows(plan.source_env, result.source_row)
          let environment = plan_env(plan.source_env.scopes, split_rows, group_parameters, runtime)
          let having_operand = evaluate_expr_scalar(plan.having, environment, runtime)?
          if arithmetic.truth_of(having_operand) != value.IsTrue { pass = false }
        }
        if pass {
          if skip > 0 {
            skip -= 1
          } else {
            found = true
            break
          }
        }
      }
      Ok(())
    }
    match attempt {
      Ok(_) => Ok(found),
      Err(error) => Err(to_db_error(error)),
    }
  } else {
    let attempt = try {
      for _row in filtered {
        if skip > 0 {
          skip -= 1
        } else {
          found = true
          break
        }
      }
      Ok(())
    }
    match attempt {
      Ok(_) => Ok(found),
      Err(error) => Err(to_db_error(error)),
    }
  }
}

stream execute_plan(plan: QueryPlan, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]], working_row: List[value.Value]?) -> Stream[List[value.Value]] {
  if plan.compound_members != null {
    let members = plan.compound_members ?? []
    let terms = compound_term_plans(members)
    let ops = compound_term_ops(members)
    let collations = column_collations(plan)
    let combined = compound_chain(terms, ops, terms.len() - 1, collations, plan.limits, outer_scopes, outer_rows)
    if plan.order_keys.len() == 0 {
      yield @take_rows(combined, plan.offset, plan.limit)
    } else {
      let extended = compound_extended_rows(combined, plan.order_keys)
      let sorted = sort.sort_limit(extended, plan.sort_keys, plan.sort_limit, plan.limits)
      let stripped = strip_key_rows(sorted, plan.columns.len())
      yield @take_rows(stripped, plan.offset, plan.limit)
    }
  } else {
  let runtime = runtime_of(plan, outer_scopes, outer_rows, working_row)
  if plan.values_rows != null {
    yield @execute_values(plan, runtime)
  } else {
    let filtered = filter_rows(source_rows(plan, runtime), plan, runtime)
    let collations = column_collations(plan)
    if plan.group != null {
      var extended: Stream[List[value.Value]] = grouped_extended_rows(filtered, plan, runtime)
      if plan.windows.len() > 0 {
        extended = grouped_window_extended_rows(filtered, plan, runtime)
      }
      if plan.order_keys.len() == 0 {
        let width = plan.columns.len()
        if plan.distinct {
          let unique = distinct_extended_rows(extended, width, collations, plan.limits)
          let stripped = strip_key_rows(unique, width)
          yield @take_rows(stripped, plan.offset, plan.limit)
        } else {
          yield @take_rows(extended, plan.offset, plan.limit)
        }
      } else {
        if plan.distinct {
          let unique = distinct_extended_rows(extended, plan.columns.len(), collations, plan.limits)
          let sorted = sort.sort_limit(unique, plan.sort_keys, plan.sort_limit, plan.limits)
          let stripped = strip_key_rows(sorted, plan.columns.len())
          yield @take_rows(stripped, plan.offset, plan.limit)
        } else {
          let sorted = sort.sort_limit(extended, plan.sort_keys, plan.sort_limit, plan.limits)
          let stripped = strip_key_rows(sorted, plan.columns.len())
          yield @take_rows(stripped, plan.offset, plan.limit)
        }
      }
    } else if plan.windows.len() > 0 {
      var records: List[List[value.Value]] = []
      for row in filtered {
        let _capacity = check_window_collect_capacity(records.len(), plan.limits)?
        records += [row]
      }
      var empty_groups: List[List[value.Value]] = []
      let window_results = compute_window_results(records, empty_groups, false, plan, runtime)?
      var ordered_records: List[List[value.Value]] = records
      var ordered_values: List[List[value.Value]] = window_results.values
      if window_results.order.len() > 0 and window_results.order.len() == records.len() {
        var next_records: List[List[value.Value]] = []
        var next_values: List[List[value.Value]] = []
        for item in window_results.order {
          next_records += [records[item]]
          next_values += [window_results.values[item]]
        }
        ordered_records = next_records
        ordered_values = next_values
      }
      if plan.order_keys.len() == 0 {
        if plan.distinct {
          let projected = window_projected_rows(ordered_records, ordered_values, plan, runtime)
          let unique = sort.distinct(projected, collations, plan.limits)
          yield @take_rows(unique, plan.offset, plan.limit)
        } else {
          let projected = window_projected_rows(ordered_records, ordered_values, plan, runtime)
          yield @take_rows(projected, plan.offset, plan.limit)
        }
      } else {
        let extended = window_extended_rows(ordered_records, ordered_values, plan, runtime)
        if plan.distinct {
          let unique = distinct_extended_rows(extended, plan.columns.len(), collations, plan.limits)
          let sorted = sort.sort_limit(unique, plan.sort_keys, plan.sort_limit, plan.limits)
          let stripped = strip_key_rows(sorted, plan.columns.len())
          yield @take_rows(stripped, plan.offset, plan.limit)
        } else {
          let sorted = sort.sort_limit(extended, plan.sort_keys, plan.sort_limit, plan.limits)
          let stripped = strip_key_rows(sorted, plan.columns.len())
          yield @take_rows(stripped, plan.offset, plan.limit)
        }
      }
    } else if plan.order_keys.len() == 0 {
      if plan.distinct {
        let projected = fused_projected_rows(plan, runtime, 0, -1, false)
        let unique = sort.distinct(projected, collations, plan.limits)
        yield @take_rows(unique, plan.offset, plan.limit)
      } else {
        yield @fused_projected_rows(plan, runtime, plan.offset, plan.limit, plan.dropped_order)
      }
    } else if !plan.distinct {
      yield @fused_ordered_rows(plan, runtime)
    } else {
      let extended = extended_rows(filtered, plan, runtime)
      let unique = distinct_extended_rows(extended, plan.columns.len(), collations, plan.limits)
      let sorted = sort.sort_limit(unique, plan.sort_keys, plan.sort_limit, plan.limits)
      let stripped = strip_key_rows(sorted, plan.columns.len())
      yield @take_rows(stripped, plan.offset, plan.limit)
    }
  }
  }
}

## Evaluates one expression once per row against enclosing scopes, compiling it once with subquery support so errors inside its subqueries surface even when there are no rows.
export proc evaluate_over_rows(connection: conn.Connection, expr: ast.Expr, scopes: List[relation.Scope], rows: List[List[List[value.Value]]], parameters: List[value.Value]) -> Result[List[value.Value], failure.DbError] {
  let now_ms = time.now()
  let facts = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: now_ms)
  let max_payload = connection.limits.sql_bytes + connection.limits.value_bytes + 4096
  let ctx = CompileContext(schema: connection.schema, snapshot: connection.snapshot, parameters: parameters, facts: facts, limits: connection.limits, max_payload: max_payload, outer_scopes: scopes, depth: 0, probe: false, view_stack: [], aliases: [], ctes: cte.CteScopeMissing, cte_stack: [], recursive_binding: null, temp: temp_scope_of(connection))
  let columns: List[ast.OutputColumn] = [ast.Output(ast.OutputExpr(expr: expr, alias: null, source_text: ""))]
  let core = ast.SelectCore(distinct: false, columns: columns, source: null, filter: null, group_by: [], having: null, windows: [])
  let select = ast.Select(with_clause: null, body: ast.Core(core), order_by: [], limit: null, offset: null)
  let plan = compile_select_with(ctx, select)?
  var out: List[value.Value] = []
  for outer_row in rows {
    var cell = value.SqlNull
    let attempt = try {
      for projected in execute_plan(plan, scopes, outer_row, null) {
        if projected.len() > 0 {
          cell = projected[0]
        }
      }
      Ok(())
    }
    match attempt {
      Ok(_) => {},
      Err(error) => { return Err(to_db_error(error)) },
    }
    out += [cell]
  }
  Ok(out)
}

proc plan_rows(plan: QueryPlan, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]], working_row: List[value.Value]?) -> Stream[List[value.Value]] {
  if plan.compound_members == null and plan.values_rows == null and plan.group == null and plan.windows.len() == 0 and plan.order_keys.len() == 0 and !plan.distinct {
    let runtime = runtime_of(plan, outer_scopes, outer_rows, working_row)
    return fused_projected_rows(plan, runtime, plan.offset, plan.limit, plan.dropped_order)
  }
  execute_plan(plan, outer_scopes, outer_rows, working_row)
}

## Runs one SELECT with enclosing scopes and rows as outer query levels, so a trigger body's NEW and OLD rows are reachable beside its FROM tables.
export proc run_select_scoped(connection: conn.Connection, select: ast.Select, parameters: List[value.Value], outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Result[conn.Cursor, failure.DbError] {
  let now_ms = time.now()
  let facts = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: now_ms)
  let max_payload = connection.limits.sql_bytes + connection.limits.value_bytes + 4096
  let ctx = CompileContext(schema: connection.schema, snapshot: connection.snapshot, parameters: parameters, facts: facts, limits: connection.limits, max_payload: max_payload, outer_scopes: outer_scopes, depth: 0, probe: false, view_stack: [], aliases: [], ctes: cte.CteScopeMissing, cte_stack: [], recursive_binding: null, temp: temp_scope_of(connection))
  let plan = compile_select_with(ctx, select)?
  var names: List[Str] = []
  for column in plan.columns {
    names += [column.name]
  }
  Ok(conn.Cursor(columns: names, rows: plan_rows(plan, outer_scopes, outer_rows, null)))
}

## Runs one SELECT over one or more joined tables, views, sqlite_schema, table-valued json_each, no table or VALUES, or a UNION, UNION ALL, INTERSECT or EXCEPT compound and returns its pulled cursor. Column names and number of columns are known before any row is read; the row stream reads one snapshot lazily and is unaffected by later changes.
export proc run_select(connection: conn.Connection, select: ast.Select, parameters: List[value.Value]) -> Result[conn.Cursor, failure.DbError] {
  run_select_scoped(connection, select, parameters, [], [])
}

## One result column of CREATE TABLE AS SELECT: its SQLite-deduplicated name and expression affinity.
export type CreateColumn = {name: Str, affinity: value.Affinity}

pure seen_name_ci(seen: List[Str], candidate: Str) -> Bool {
  let folded = ascii_fold(candidate)
  for item in seen {
    if ascii_fold(item) == folded { return true }
  }
  false
}

pure ctas_column_names(names: List[Str]) -> List[Str] {
  var seen: List[Str] = []
  var out: List[Str] = []
  var index = 0
  while index < names.len() {
    let original = names[index]
    let folded_original = ascii_fold(original)
    var candidate = if folded_original == "true" or folded_original == "false" { "column" + f"{index + 1}" } else { original }
    var count = 1
    while seen_name_ci(seen, candidate) {
      var keep = candidate.byte_len()
      if keep > 0 {
        var j = keep - 1
        while j > 0 and (candidate.byte_at(j) ?? 0) >= 48 and (candidate.byte_at(j) ?? 0) <= 57 { j -= 1 }
        if (candidate.byte_at(j) ?? 0) == 58 { keep = j }
      }
      let prefix = if keep > 0 { candidate.byte_slice(0, keep) } else { "" }
      candidate = prefix + ":" + f"{count}"
      count += 1
    }
    seen += [candidate]
    out += [candidate]
    index += 1
  }
  out
}

## Result columns for CREATE TABLE AS SELECT: SQLite's deduplicated column names and expression affinities.
export proc create_select_columns(connection: conn.Connection, select: ast.Select, parameters: List[value.Value]) -> Result[List[CreateColumn], failure.DbError] {
  let now_ms = time.now()
  let facts = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: now_ms)
  let max_payload = connection.limits.sql_bytes + connection.limits.value_bytes + 4096
  let ctx = CompileContext(schema: connection.schema, snapshot: connection.snapshot, parameters: parameters, facts: facts, limits: connection.limits, max_payload: max_payload, outer_scopes: [], depth: 0, probe: false, view_stack: [], aliases: [], ctes: cte.CteScopeMissing, cte_stack: [], recursive_binding: null, temp: temp_scope_of(connection))
  let plan = compile_select_with(ctx, select)?
  var raw_names: List[Str] = []
  for column in plan.columns {
    raw_names += [column.name]
  }
  let names = ctas_column_names(raw_names)
  var out: List[CreateColumn] = []
  var index = 0
  while index < plan.columns.len() {
    out += [CreateColumn(name: names[index], affinity: plan.columns[index].affinity)]
    index += 1
  }
  Ok(out)
}
