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
use src.rel.query.functions as function_dispatch
use src.rel.query.group as grouping
use src.rel.query.join as join_layout
use src.rel.query.subquery as subquery
use src.rel.query.window as window_support
use src.rel.value.affinity
use src.rel.value.arithmetic
use src.rel.value.compare as value_compare
use src.rel.value.number
use src.storage.codec.record
use src.storage.tree.table as table_tree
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
}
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
type Runner = {plan: grouping.AggregatePlan, state: aggregate.AggregateState, seen: List[List[value.Value]], pending: List[BufferedRow], best: value.Value, has_best: Bool}
type GroupAccum = {keys: List[value.Value], source_row: List[value.Value], row_count: Int, reg_hit: Bool, runners: List[Runner]}
type StepResult = {group: GroupAccum, buffered: Int}
type TableSourcePlan = {table: schema.Table, seek_rowid: Int?}
enum SourcePlan { PlanNone, PlanTable(TableSourcePlan), PlanSystem, PlanSystemTemp, PlanView(QueryPlan), PlanSubquery(QueryPlan), PlanFunction(FunctionPlan), PlanJoin(JoinPlan), PlanWorking, PlanCteRecursion(RecursiveCtePlan) }
enum CompoundMember { CompoundRoot(QueryPlan), CompoundNext(ast.CompoundOp, QueryPlan) }
type BaseTableData = {table: schema.Table}
type BaseViewData = {inner: QueryPlan}
enum SourceBase { BaseNone, BaseTable(BaseTableData), BaseSystem, BaseSystemTemp, BaseView(BaseViewData), BaseSubquery(QueryPlan), BaseFunction(FunctionPlan), BaseJoin(JoinPlan), BaseWorking, BaseCteRecursion(RecursiveCtePlan) }
type CompiledSource = {scope: relation.Scope, display_names: List[Str], needs_unique: List[Bool], has_right_full: Bool, source_name: Str?, base: SourceBase, star_all: List[join_layout.StarEntry], star_sources: List[join_layout.StarSource], subs: List[SubqueryEntry]}
enum SubqueryKind { SubqueryScalar, SubqueryExists, SubqueryIn }
enum SubqueryBody { Precompute(Bool, List[List[value.Value]], failure.DbError?), Live(QueryPlan) }
type SubqueryEntry = {columns: List[ColumnMeta], body: SubqueryBody}
type SubqueryCall = {entry: SubqueryEntry}
type SubqueryCallEnvelope = {subquery_call: SubqueryCall}
type SubqueryCallEnv = {scopes: List[relation.Scope], rows: List[List[value.Value]], parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, subquery_call: SubqueryCall}
type RewrittenExpr = {expr: ast.Expr, subs: List[SubqueryEntry]}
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
}
type CompileContext = {schema: schema.Schema, snapshot: cpage.Snapshot, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, max_payload: Int, outer_scopes: List[relation.Scope], depth: Int, probe: Bool, view_stack: List[Str], aliases: List[AliasValue], ctes: cte.CteScopeRef, cte_stack: List[Str], recursive_binding: RecursiveBinding?, temp: TempScope}
type CompiledOutput = {columns: List[ColumnMeta], has_collation: List[Bool], items: List[OutputItem], aliases: List[AliasBinding], named_outputs: List[AliasBinding], subs: List[SubqueryEntry]}
type CompiledWindowPass = {pass: window_support.WindowPassPlan, subs: List[SubqueryEntry]}
type OrderCompiled = {keys: List[OrderKeyPlan], sort_keys: List[sort.SortKey], subs: List[SubqueryEntry]}
type LimitsCompiled = {limit: Int, offset: Int}
type StarPart = {columns: List[ColumnMeta], items: List[OutputItem]}
type CollInfo = {kind: value.Collation, explicit: Bool, has: Bool}
type PeeledOrdinal = {core: ast.Expr, has_collate: Bool, collation: Str?}
enum ColumnResolution { ColumnFound(Int, Int, Bool), ColumnString, ColumnMissing }
enum SourceChoice { ChoiceNone, ChoiceTable(schema.Table), ChoiceView(schema.View, Bool), ChoiceSystem, ChoiceSystemTemp }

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
      var real_matches: List[Int] = []
      var rowid_matches: List[Int] = []
      var index = 0
      while index < scope.columns.len() {
        let column = scope.columns[index]
        let usable = reference.table != null or !column.hidden
        if usable and column_qualifies(column, reference) {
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
        return Ok(ColumnFound(depth, real_matches[0], false))
      }
      if real_matches.len() > 1 {
        return Err(failure.DbError.Sql(message: "ambiguous column name: " + column_display(reference)))
      }
      if rowid_matches.len() == 1 {
        return Ok(ColumnFound(depth, rowid_matches[0], true))
      }
      if rowid_matches.len() > 1 {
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
      let subs = left_compiled.subs + right_compiled.subs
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
      let subs = subject.subs + low.subs + high.subs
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
          let entry = build_subquery_entry(ctx, select, full, SubqueryIn)?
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
          let entry = build_subquery_entry(ctx, select_ast, full, SubqueryIn)?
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
      let entry = build_subquery_entry(ctx, select, full, SubqueryExists)?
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
      let entry = build_subquery_entry(ctx, select, full, SubqueryScalar)?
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

pure substitute_aliases_expr(expr: ast.Expr, source_scope: relation.Scope, aliases: List[AliasBinding], items: List[OutputItem]) -> Result[ast.Expr, failure.DbError] {
  match expr {
    ast.Literal(_) => Ok(expr),
    ast.Boolean(_) => Ok(expr),
    ast.Parameter(_) => Ok(expr),
    ast.Column(reference) => {
      if reference.table != null or reference.schema != null { return Ok(expr) }
      match resolve_column_ref(reference, [source_scope])? {
        ColumnFound(_, _, _) => Ok(expr),
        else => {
          let binding = find_named_output(aliases, reference.name)
          match binding {
            null => Ok(expr),
            else => Ok(alias_value_expr(binding ?? AliasBinding(name: "", output_index: 0, affinity: value.NoAffinity, collation: value.Binary, raw: null), items, source_scope)),
          }
        },
      }
    },
    ast.Unary(op, inner) => Ok(ast.Unary(op, substitute_aliases_expr(inner, source_scope, aliases, items)?)),
    ast.Binary(op, left, right) => {
      let new_left = substitute_aliases_expr(left, source_scope, aliases, items)?
      let new_right = substitute_aliases_expr(right, source_scope, aliases, items)?
      Ok(ast.Binary(op, new_left, new_right))
    },
    ast.Pattern(test) => {
      let subject = substitute_aliases_expr(test.subject, source_scope, aliases, items)?
      let pattern = substitute_aliases_expr(test.pattern, source_scope, aliases, items)?
      let escape = substitute_expr_option(test.escape, source_scope, aliases, items)?
      Ok(ast.Pattern(ast.PatternTest(op: test.op, negated: test.negated, subject: subject, pattern: pattern, escape: escape)))
    },
    ast.Between(range) => {
      let subject = substitute_aliases_expr(range.subject, source_scope, aliases, items)?
      let low = substitute_aliases_expr(range.low, source_scope, aliases, items)?
      let high = substitute_aliases_expr(range.high, source_scope, aliases, items)?
      Ok(ast.Between(ast.RangeTest(negated: range.negated, subject: subject, low: low, high: high)))
    },
    ast.In(test) => {
      let subject = substitute_aliases_expr(test.subject, source_scope, aliases, items)?
      match test.source {
        ast.InList(list) => {
          var items_out: List[ast.Expr] = []
          for item in list { items_out += [substitute_aliases_expr(item, source_scope, aliases, items)?] }
          Ok(ast.In(ast.InTest(negated: test.negated, subject: subject, source: ast.InList(items_out))))
        },
        ast.InSelect(select) => Ok(ast.In(ast.InTest(negated: test.negated, subject: subject, source: ast.InSelect(select)))),
        ast.InTable(table) => Ok(ast.In(ast.InTest(negated: test.negated, subject: subject, source: ast.InTable(table)))),
      }
    },
    ast.Collate(inner, name) => Ok(ast.Collate(substitute_aliases_expr(inner, source_scope, aliases, items)?, name)),
    ast.Cast(inner, name) => Ok(ast.Cast(substitute_aliases_expr(inner, source_scope, aliases, items)?, name)),
    ast.Case(node) => {
      let subject = substitute_expr_option(node.subject, source_scope, aliases, items)?
      var arms: List[ast.CaseArm] = []
      for arm in node.arms {
        let condition = substitute_aliases_expr(arm.condition, source_scope, aliases, items)?
        let result = substitute_aliases_expr(arm.result, source_scope, aliases, items)?
        arms += [ast.CaseArm(condition: condition, result: result)]
      }
      let otherwise = substitute_expr_option(node.otherwise, source_scope, aliases, items)?
      Ok(ast.Case(ast.CaseExpr(subject: subject, arms: arms, otherwise: otherwise)))
    },
    ast.Function(call) => Ok(ast.Function(substitute_function_call(call, source_scope, aliases, items)?)),
    ast.Exists(select) => Ok(ast.Exists(select)),
    ast.Scalar(select) => Ok(ast.Scalar(select)),
    ast.RowValue(list) => {
      var items_out: List[ast.Expr] = []
      for item in list { items_out += [substitute_aliases_expr(item, source_scope, aliases, items)?] }
      Ok(ast.RowValue(items_out))
    },
    ast.Raise(action, payload) => {
      let new_payload = substitute_expr_option(payload, source_scope, aliases, items)?
      Ok(ast.Raise(action, new_payload))
    },
  }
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
    BaseTable(info) => PlanTable(TableSourcePlan(table: info.table, seek_rowid: null)),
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
  let plan = JoinPlan(kind: join.kind, layout: layout, left: left_plan, right: right_plan, left_scope: left.scope, right_scope: right.scope, left_env: make_env_split(left.scope), on_env: make_env_split(layout.scope), on: on_expr, using_scope: using_plan.scope, using_expr: using_plan.expr, right_correlated: right_correlated)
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

proc compile_core(ctx: CompileContext, select: ast.Select, core: ast.SelectCore) -> Result[QueryPlan, failure.DbError] {
  let limits_parameters = ctx.limits.parameters
  let parameter_count = if limits_parameters > ctx.parameters.len() { limits_parameters } else { ctx.parameters.len() }
  let hidden_base = parameter_count + 1
  let prepared = window_support.prepare_select(core.windows, core.columns, select.order_by, hidden_base)?
  let source = compile_source(ctx, 0, core.source, null)?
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
    let having_alias = find_window_alias(core.having ?? ast.Literal(value.SqlNull), source.scope, output.aliases, output.items, hidden_base)?
    if having_alias != null {
      return Err(failure.DbError.Sql(message: "misuse of aliased window function " + (having_alias ?? "")))
    }
    let substituted = substitute_aliases_expr(core.having ?? ast.Literal(value.SqlNull), source.scope, output.aliases, output.items)?
    let compiled = compile_expr(alias_ctx, base, substituted, [source.scope], true, false)?
    base += compiled.subs.len()
    total_subs = total_subs + compiled.subs
    having_expr = compiled.expr
  }
  var filter_expr: ast.Expr? = null
  if core.filter != null {
    let filter_alias = find_window_alias(core.filter ?? ast.Literal(value.SqlNull), source.scope, output.aliases, output.items, hidden_base)?
    if filter_alias != null {
      return Err(failure.DbError.Sql(message: "misuse of aliased window function " + (filter_alias ?? "")))
    }
    let substituted = substitute_aliases_expr(core.filter ?? ast.Literal(value.SqlNull), source.scope, output.aliases, output.items)?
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
        let group_alias = find_window_alias(term, source.scope, output.aliases, output.items, hidden_base)?
        if group_alias != null {
          return Err(failure.DbError.Sql(message: "misuse of aliased window function " + (group_alias ?? "")))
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
  let source_plan = match source.base {
    BaseNone => PlanNone,
    BaseTable(info) => {
      var found_seek: Int? = null
      if filter_expr != null {
        found_seek = seek_from_filter(filter_expr ?? ast.Literal(value.SqlNull), info.table, source.scope, ctx.parameters)
      }
      PlanTable(TableSourcePlan(table: info.table, seek_rowid: found_seek))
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
    subqueries: total_subs,
    result_exprs: result_exprs,
    result_has_collation: result_has_collation,
    compound_members: null,
    fts: fts_plan,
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
  match record.decode(data) {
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
  }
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

proc lookup_subquery_entry(entries: List[SubqueryEntry], index: Int) -> Result[SubqueryEntry, failure.DbError] {
  if index < 0 or index >= entries.len() {
    return Err(failure.DbError.Mismatch(message: "subquery plan index out of range"))
  }
  Ok(entries[index])
}

proc collect_scalar_rows(plan: QueryPlan, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Result[List[List[value.Value]], failure.DbError] {
  var rows: List[List[value.Value]] = []
  let attempt = try {
    for row in execute_plan(plan, outer_scopes, outer_rows, null) {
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
    for row in execute_plan(plan, outer_scopes, outer_rows, null) {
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

proc build_subquery_entry(ctx: CompileContext, select: ast.Select, outer_scopes: List[relation.Scope], kind: SubqueryKind) -> Result[SubqueryEntry, failure.DbError] {
  let plan = compile_nested_plan(ctx, select, outer_scopes)?
  if ctx.probe {
    return Ok(SubqueryEntry(columns: plan.columns, body: Precompute(true, [], null)))
  }
  let probe_ctx = CompileContext(schema: ctx.schema, snapshot: ctx.snapshot, parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits, max_payload: ctx.max_payload, outer_scopes: [], depth: ctx.depth + 1, probe: true, view_stack: ctx.view_stack, aliases: [], ctes: ctx.ctes, cte_stack: ctx.cte_stack, recursive_binding: null, temp: ctx.temp)
  let probe_ok = match compile_select_with(probe_ctx, select) {
    Ok(_) => true,
    Err(_) => false,
  }
  if !probe_ok {
    return Ok(SubqueryEntry(columns: plan.columns, body: Live(plan)))
  }
  let live_entry = SubqueryEntry(columns: plan.columns, body: Live(plan))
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
      Ok(SubqueryEntry(columns: plan.columns, body: Precompute(true, stored_rows, null)))
    },
    Err(error) => Ok(SubqueryEntry(columns: plan.columns, body: Precompute(false, [], error))),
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

proc join_candidate_matches(plan: JoinPlan, runtime: SourceRuntime, left_row: List[value.Value], right_row: List[value.Value], combined_row: List[value.Value]) -> Result[Bool, failure.DbError] {
  if plan.using_expr != null {
    let values = join_layout.using_values(plan.layout, left_row, right_row)
    let env = plan_env([plan.using_scope], [values], runtime.parameters, runtime)
    let result = evaluate_expr_scalar(plan.using_expr ?? ast.Literal(value.SqlNull), env, runtime)?
    if arithmetic.truth_of(result) != value.IsTrue {
      return Ok(false)
    }
  }
  if plan.on != null {
    let env_rows = env_split_rows(plan.on_env, combined_row)
    let env = plan_env(plan.on_env.scopes, env_rows, runtime.parameters, runtime)
    let result = evaluate_expr_scalar(plan.on ?? ast.Literal(value.SqlNull), env, runtime)?
    if arithmetic.truth_of(result) != value.IsTrue {
      return Ok(false)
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

stream join_rows(plan: JoinPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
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
  if is_right or is_full {
    var right_rows: List[List[value.Value]] = []
    for right_row in source_plan_rows(plan.right, runtime, [], []) {
      let _ = check_join_capacity(right_rows.len(), runtime.limits)?
      right_rows += [right_row]
    }
    var right_matched: Map[Bool] = {}
    for left_row in source_plan_rows(plan.left, runtime, [], []) {
      var left_matched = false
      var index = 0
      while index < right_rows.len() {
        let right_row = right_rows[index]
        let combined = join_layout.build_row(layout, left_row, right_row)
        let matched = join_candidate_matches(plan, runtime, left_row, right_row, combined)?
        if matched {
          left_matched = true
          right_matched[f"{index}"] = true
          yield combined
        }
        index += 1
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
        let holds = join_candidate_matches(plan, runtime, left_row, right_row, combined)?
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
    for left_row in source_plan_rows(plan.left, runtime, [], []) {
      var matched = false
      var index = 0
      while index < right_rows.len() {
        let right_row = right_rows[index]
        let combined = join_layout.build_row(layout, left_row, right_row)
        let holds = join_candidate_matches(plan, runtime, left_row, right_row, combined)?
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
    var seen: List[List[value.Value]] = []
    var queue: List[List[value.Value]] = []
    var head = 0
    var generated = 0
    var stop = false
    for term in info.initial {
      if stop { break }
      for row in execute_plan(term, runtime.outer_scopes, runtime.outer_rows, null) {
        if stop { break }
        var skip_row = false
        if info.distinct {
          if tuple_seen(seen, row, collations) { skip_row = true }
        }
        if !skip_row {
          let _capacity = check_recursive_limit(generated, runtime.limits)?
          if info.distinct { seen += [row] }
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
          if info.distinct {
            if tuple_seen(seen, row, collations) { skip_row = true }
          }
          if !skip_row {
            let _capacity = check_recursive_limit(generated, runtime.limits)?
            if info.distinct { seen += [row] }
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

stream source_plan_rows(sp: SourcePlan, runtime: SourceRuntime, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  match sp {
    PlanNone => {
      let empty: List[value.Value] = []
      yield empty
    },
    PlanTable(info) => {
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
          let raw = decode_table_record(item.record, info.table.root_page)?
          let mapped = map_table_row(info.table, raw, item.rowid)?
          var source_values = mapped
          if !info.table.body.without_rowid {
            source_values += [value.SqlInt(item.rowid)]
          }
          yield source_values
        }
      } else {
        for row in catalog.scan_rows(runtime.snapshot, info.table, runtime.max_payload) {
          if info.table.body.without_rowid {
            yield row.values
          } else {
            var source_values = row.values
            source_values += [value.SqlInt(row.rowid ?? 0)]
            yield source_values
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
      for row in join_rows(info, runtime) {
        yield row
      }
    },
  }
}

stream source_rows(plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  for row in source_plan_rows(plan.source, runtime, [], []) {
    yield row
  }
}

stream filter_rows(rows: Stream[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  if plan.filter == null {
    for row in rows {
      yield row
    }
  } else {
    let filter_expr = plan.filter ?? ast.Literal(value.SqlNull)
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

stream project_rows(rows: Stream[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
  for row in rows {
    var output: List[value.Value] = []
    for item in plan.output {
      output += [evaluate_output(item, row, plan, runtime)?]
    }
    yield output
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

stream extended_rows(rows: Stream[List[value.Value]], plan: QueryPlan, runtime: SourceRuntime) -> Stream[List[value.Value]] {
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
}

pure output_prefix_equal(left: List[value.Value], right: List[value.Value], collations: List[value.Collation]) -> Bool {
  var index = 0
  while index < collations.len() {
    if value_compare.compare_values(left[index], right[index], collations[index]) != 0 {
      return false
    }
    index += 1
  }
  true
}

pure check_distinct_capacity(held: Int, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  if held >= limits.sort_rows {
    return Err(failure.DbError.ResourceLimit(limit: "sort_rows", message: f"distinct would hold {held + 1} rows, exceeding the limit of {limits.sort_rows}"))
  }
  Ok(())
}

stream distinct_extended_rows(rows: Stream[List[value.Value]], width: Int, collations: List[value.Collation], limits: transaction.Limits) -> Stream[List[value.Value]] {
  var seen: List[List[value.Value]] = []
  for row in rows {
    let prefix = row[..width]
    var duplicate = false
    for previous in seen {
      if output_prefix_equal(previous, prefix, collations) {
        duplicate = true
        break
      }
    }
    if !duplicate {
      let _ = check_distinct_capacity(seen.len(), limits)?
      seen += [prefix]
      yield row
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
    if current.has_keys and output_order.len() == count {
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

pure keys_equal(left: List[value.Value], right: List[value.Value], keys: List[grouping.GroupKeyPlan]) -> Bool {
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
          runners += [Runner(plan: ap, state: state_value, seen: [], pending: [], best: value.SqlNull, has_best: false)]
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
        if tuple_seen(seen, arg_values, ap.distinct_collations) {
          should_step = false
        } else {
          let _ = check_buffer_capacity(buffered, runtime.limits)?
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

stream group_rows(rows: Stream[List[value.Value]], plan: grouping.GroupPlan, shape: grouping.EnvShape, runtime: SourceRuntime) -> Stream[grouping.GroupResult] {
  var group_list: List[GroupAccum] = []
  var buffered = 0
  let source_width = shape_width(shape)
  let use_first_row_flag = if plan.keys.len() > 0 { true } else { !plan_has_unfiltered_minmax(plan) }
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
      let _ = check_group_capacity(group_list.len(), runtime.limits)?
      let started = start_runners(plan)?
      let fresh = GroupAccum(keys: key_values, source_row: null_values(source_width), row_count: 0, reg_hit: false, runners: started)
      let stepped = step_group_row(fresh, row, environment, use_first_row_flag, plan, runtime, buffered)?
      group_list += [stepped.group]
      buffered = stepped.buffered
    } else {
      let current = group_list[found]
      let stepped = step_group_row(current, row, environment, use_first_row_flag, plan, runtime, buffered)?
      group_list = group_list[..found] + [stepped.group] + group_list[found+1..]
      buffered = stepped.buffered
    }
  }
  if group_list.len() == 0 and plan.keys.len() == 0 {
    let started = start_runners(plan)?
    group_list += [GroupAccum(keys: [], source_row: null_values(source_width), row_count: 0, reg_hit: false, runners: started)]
  }
  for group in group_list {
    let finished = finalize_group(group, plan, runtime.limits)?
    yield finished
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
      for _row in execute_plan(plan, outer_scopes, outer_rows, null) {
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
        let projected = project_rows(filtered, plan, runtime)
        let unique = sort.distinct(projected, collations, plan.limits)
        yield @take_rows(unique, plan.offset, plan.limit)
      } else {
        let projected = project_rows(filtered, plan, runtime)
        yield @take_rows(projected, plan.offset, plan.limit)
      }
    } else {
      let extended = extended_rows(filtered, plan, runtime)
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
  Ok(conn.Cursor(columns: names, rows: execute_plan(plan, outer_scopes, outer_rows, null)))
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
