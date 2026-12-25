##! SELECT execution over one table, one view, sqlite_schema, table-valued json_each, VALUES, no table or nested joins as a pulled connection.Cursor, with lazy source scans, an equality rowid seek, static expression validation, output naming, DISTINCT, ORDER BY, LIMIT, OFFSET and inner, cross, left, right, full, NATURAL, USING and comma joins with SQLite column merging. Later units' subqueries, aggregates, group by, windows, compound selects, WITH and JSON scalar functions fail Unsupported by name.

use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.relation
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.catalog.catalog
use src.rel.expr as rel_expr
use src.rel.functions.json as fn_json
use src.rel.operators.sort
use src.rel.query.functions as function_dispatch
use src.rel.query.join as join_layout
use src.rel.value.affinity
use src.rel.value.arithmetic
use src.rel.value.compare as value_compare
use src.rel.value.number
use src.storage.codec.record
use src.storage.tree.table as table_tree
use src.storage.tree.types as tree

type ColumnMeta = {name: Str, affinity: value.Affinity, collation: value.Collation}
enum OutputSource { OutputColumn(Int), OutputCompute(ast.Expr) }
type OutputItem = {source: OutputSource}
type AliasBinding = {name: Str, output_index: Int, affinity: value.Affinity, collation: value.Collation}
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
type SourceRuntime = {snapshot: cpage.Snapshot, max_payload: Int, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits}
type TableSourcePlan = {table: schema.Table, seek_rowid: Int?}
enum SourcePlan { PlanNone, PlanTable(TableSourcePlan), PlanSystem, PlanView(QueryPlan), PlanFunction(FunctionPlan), PlanJoin(JoinPlan) }
type BaseTableData = {table: schema.Table}
type BaseViewData = {inner: QueryPlan}
enum SourceBase { BaseNone, BaseTable(BaseTableData), BaseSystem, BaseView(BaseViewData), BaseFunction(FunctionPlan), BaseJoin(JoinPlan) }
type CompiledSource = {scope: relation.Scope, display_names: List[Str], needs_unique: List[Bool], has_right_full: Bool, source_name: Str?, base: SourceBase, star_all: List[join_layout.StarEntry], star_sources: List[join_layout.StarSource]}
type QueryPlan = {
  columns: List[ColumnMeta],
  output: List[OutputItem],
  source: SourcePlan,
  source_scope: relation.Scope,
  source_env: EnvSplit,
  values_rows: List[List[ast.Expr]]?,
  filter: ast.Expr?,
  where_aliases: List[AliasBinding],
  where_alias_scope: relation.Scope,
  distinct: Bool,
  order_keys: List[OrderKeyPlan],
  sort_keys: List[sort.SortKey],
  sort_limit: Int,
  limit: Int,
  offset: Int,
  order_aliases: List[AliasBinding],
  order_alias_scope: relation.Scope,
  parameters: List[value.Value],
  facts: relation.Facts,
  limits: transaction.Limits,
  max_payload: Int,
  snapshot: cpage.Snapshot,
}
type CompileContext = {schema: schema.Schema, snapshot: cpage.Snapshot, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits, max_payload: Int}
type CompiledOutput = {columns: List[ColumnMeta], items: List[OutputItem], aliases: List[AliasBinding], named_outputs: List[AliasBinding]}
type OrderCompiled = {keys: List[OrderKeyPlan], sort_keys: List[sort.SortKey]}
type LimitsCompiled = {limit: Int, offset: Int}
type StarPart = {columns: List[ColumnMeta], items: List[OutputItem]}
type CollInfo = {kind: value.Collation, explicit: Bool, has: Bool}
type PeeledOrdinal = {core: ast.Expr, has_collate: Bool, collation: Str?}
enum ColumnResolution { ColumnFound(Int, Int, Bool), ColumnString, ColumnMissing }
enum SourceChoice { ChoiceNone, ChoiceTable(schema.Table), ChoiceView(schema.View), ChoiceSystem }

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
  let folded = ascii_fold(name)
  if folded == "binary" { Ok(value.Binary) } else if folded == "nocase" { Ok(value.NoCase) } else if folded == "rtrim" { Ok(value.RTrim) } else { Err(failure.DbError.Sql(message: "no such collation sequence: " + name)) }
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

proc validate_expr(expr: ast.Expr, scopes: List[relation.Scope], aliases: List[AliasBinding]) -> Result[List[Int], failure.DbError] {
  match expr {
    ast.Literal(_) => Ok([]),
    ast.Boolean(_) => Ok([]),
    ast.Parameter(_) => Ok([]),
    ast.Column(reference) => {
      let resolved = resolve_column_ref(reference, scopes)?
      match resolved {
        ColumnFound(_, _, _) => Ok([]),
        ColumnString => {
          if aliases.len() > 0 and reference.table == null and reference.schema == null {
            var found: Int? = null
            for binding in aliases {
              if found == null and ident_eq(binding.name, reference.name) {
                found = binding.output_index
              }
            }
            if found != null { return Ok([found ?? 0]) }
          }
          Ok([])
        },
        ColumnMissing => {
          if reference.table == null and reference.schema == null {
            var found: Int? = null
            for binding in aliases {
              if found == null and ident_eq(binding.name, reference.name) {
                found = binding.output_index
              }
            }
            if found != null {
              return Ok([found ?? 0])
            }
          }
          if reference.double_quoted and reference.table == null and reference.schema == null {
            return Ok([])
          }
          Err(failure.DbError.Sql(message: "no such column: " + column_display(reference)))
        }
      }
    },
    ast.Unary(_, inner) => validate_expr(inner, scopes, aliases),
    ast.Binary(op, left, right) => {
      match op {
        ast.JsonExtract => Err(failure.DbError.Unsupported(feature: "json function", message: "JSON operator is not supported")),
        ast.JsonExtractText => Err(failure.DbError.Unsupported(feature: "json function", message: "JSON operator is not supported")),
        else => {
          let left_needed = validate_expr(left, scopes, aliases)?
          let right_needed = validate_expr(right, scopes, aliases)?
          Ok(left_needed + right_needed)
        }
      }
    },
    ast.Pattern(test) => {
      var needed = validate_expr(test.subject, scopes, aliases)?
      needed = needed + validate_expr(test.pattern, scopes, aliases)?
      if test.escape != null {
        needed = needed + validate_expr(test.escape ?? ast.Literal(value.SqlNull), scopes, aliases)?
      }
      Ok(needed)
    },
    ast.Between(range) => {
      var needed = validate_expr(range.subject, scopes, aliases)?
      needed = needed + validate_expr(range.low, scopes, aliases)?
      needed = needed + validate_expr(range.high, scopes, aliases)?
      Ok(needed)
    },
    ast.In(test) => {
      var needed = validate_expr(test.subject, scopes, aliases)?
      match test.source {
        ast.InList(items) => {
          for item in items {
            needed = needed + validate_expr(item, scopes, aliases)?
          }
          Ok(needed)
        },
        ast.InSelect(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported")),
        ast.InTable(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported")),
      }
    },
    ast.Collate(inner, name) => {
      let _ = parse_collation(name)?
      validate_expr(inner, scopes, aliases)
    },
    ast.Cast(inner, _) => validate_expr(inner, scopes, aliases),
    ast.Case(node) => {
      var needed: List[Int] = []
      if node.subject != null {
        needed = needed + validate_expr(node.subject ?? ast.Literal(value.SqlNull), scopes, aliases)?
      }
      for arm in node.arms {
        needed = needed + validate_expr(arm.condition, scopes, aliases)?
        needed = needed + validate_expr(arm.result, scopes, aliases)?
      }
      if node.otherwise != null {
        needed = needed + validate_expr(node.otherwise ?? ast.Literal(value.SqlNull), scopes, aliases)?
      }
      Ok(needed)
    },
    ast.Function(call) => {
      var needed: List[Int] = []
      for arg in call.args {
        needed = needed + validate_expr(arg, scopes, aliases)?
      }
      let _ = function_dispatch.check_call(call.name, call.args.len(), call.star, call.distinct, call.order_by.len() > 0, call.filter != null, call.over != null)?
      Ok(needed)
    },
    ast.Exists(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported")),
    ast.Scalar(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported")),
    ast.RowValue(items) => {
      var needed: List[Int] = []
      for item in items {
        needed = needed + validate_expr(item, scopes, aliases)?
      }
      Ok(needed)
    },
    ast.Raise(_, _) => Err(failure.DbError.Sql(message: "RAISE() may only be used within a trigger-program")),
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
    else => Ok(value.NoAffinity),
  }
}

pure no_coll_info() -> CollInfo {
  CollInfo(kind: value.Binary, explicit: false, has: false)
}

pure first_explicit_list(exprs: List[ast.Expr]) -> Str? {
  for item in exprs {
    let name = syntactic_explicit(item)
    if name != null { return name }
  }
  null
}

pure syntactic_explicit(expr: ast.Expr) -> Str? {
  match expr {
    ast.Collate(_, name) => name,
    ast.Cast(inner, _) => syntactic_explicit(inner),
    ast.Unary(_, inner) => syntactic_explicit(inner),
    ast.Binary(_, left, right) => {
      let left_name = syntactic_explicit(left)
      if left_name != null { return left_name }
      syntactic_explicit(right)
    },
    ast.Pattern(test) => {
      let first = syntactic_explicit(test.pattern)
      if first != null { return first }
      let second = syntactic_explicit(test.subject)
      if second != null { return second }
      if test.escape != null {
        return syntactic_explicit(test.escape ?? ast.Literal(value.SqlNull))
      }
      null
    },
    ast.Between(range) => {
      let first = syntactic_explicit(range.subject)
      if first != null { return first }
      let second = syntactic_explicit(range.low)
      if second != null { return second }
      syntactic_explicit(range.high)
    },
    ast.In(test) => {
      let subject_name = syntactic_explicit(test.subject)
      if subject_name != null { return subject_name }
      match test.source {
        ast.InList(items) => first_explicit_list(items),
        else => null,
      }
    },
    ast.Case(node) => {
      if node.subject != null {
        let subject_name = syntactic_explicit(node.subject ?? ast.Literal(value.SqlNull))
        if subject_name != null { return subject_name }
      }
      for arm in node.arms {
        let condition_name = syntactic_explicit(arm.condition)
        if condition_name != null { return condition_name }
        let result_name = syntactic_explicit(arm.result)
        if result_name != null { return result_name }
      }
      if node.otherwise != null {
        return syntactic_explicit(node.otherwise ?? ast.Literal(value.SqlNull))
      }
      null
    },
    ast.Function(call) => first_explicit_list(call.args),
    else => null,
  }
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

pure contains_int(items: List[Int], target: Int) -> Bool {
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

pure alias_scope_of(bindings: List[AliasBinding]) -> relation.Scope {
  var columns: List[relation.ScopeColumn] = []
  for binding in bindings {
    columns += [relation.ScopeColumn(source: null, name: binding.name, affinity: binding.affinity, collation: binding.collation, hidden: false, rowid: false)]
  }
  relation.Scope(columns: columns)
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
      out += [AliasBinding(name: column.name, output_index: base_index + index, affinity: column.affinity, collation: column.collation)]
    }
    index += 1
  }
  out
}

proc compile_output(ctx: CompileContext, source: CompiledSource, output_columns: List[ast.OutputColumn]) -> Result[CompiledOutput, failure.DbError] {
  var metas: List[ColumnMeta] = []
  var items: List[OutputItem] = []
  var aliases: List[AliasBinding] = []
  var named_outputs: List[AliasBinding] = []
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
        metas = metas + part.columns
        items = items + part.items
      },
      ast.TableColumns(qualifier) => {
        let entries = star_source_entries(source, qualifier)?
        let part = compile_star_entries(source, entries)?
        let base_index = metas.len()
        named_outputs = add_named_outputs(named_outputs, part.columns, base_index)
        metas = metas + part.columns
        items = items + part.items
      },
      ast.Output(out) => {
        let scopes: List[relation.Scope] = [source.scope]
        let _ = validate_expr(out.expr, scopes, [])?
        let name = if out.alias != null {
          out.alias ?? out.source_text
        } else {
          default_output_name(out.expr, source.scope, source.display_names, out.source_text)?
        }
        let column_affinity = expr_affinity(out.expr, scopes)?
        let column_collation = result_collation(out.expr, scopes)?
        let output_index = metas.len()
        metas += [ColumnMeta(name: name, affinity: column_affinity, collation: column_collation)]
        items += [OutputItem(source: OutputCompute(out.expr))]
        if out.alias != null {
          let alias_name = out.alias ?? ""
          if !has_binding(aliases, alias_name) {
            aliases += [AliasBinding(name: alias_name, output_index: output_index, affinity: column_affinity, collation: column_collation)]
          }
          if !has_binding(named_outputs, alias_name) {
            named_outputs += [AliasBinding(name: alias_name, output_index: output_index, affinity: column_affinity, collation: column_collation)]
          }
        }
      },
    }
  }
  if metas.len() > ctx.limits.columns {
    return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many columns"))
  }
  Ok(CompiledOutput(columns: metas, items: items, aliases: aliases, named_outputs: named_outputs))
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

proc compile_order(terms: List[ast.OrderTerm], source_scope: relation.Scope, columns: List[ColumnMeta], aliases: List[AliasBinding], alias_scope: relation.Scope, named_outputs: List[AliasBinding]) -> Result[OrderCompiled, failure.DbError] {
  var keys: List[OrderKeyPlan] = []
  var sort_keys: List[sort.SortKey] = []
  let scopes: List[relation.Scope] = if aliases.len() > 0 { [alias_scope, source_scope] } else { [source_scope] }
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
        let binding = named ?? AliasBinding(name: "", output_index: 0, affinity: value.NoAffinity, collation: value.Binary)
        let coll = if peeled.has_collate {
          parse_collation(peeled.collation ?? "")?
        } else {
          binding.collation
        }
        key_plan = OrderKeyPlan(source: OrderOutput(binding.output_index), collation: coll, direction: direction, nulls: nulls)
      } else {
        let _ = validate_expr(term.expr, scopes, [])?
        let info = expr_collation_info(term.expr, scopes)?
        let coll = if info.has { info.kind } else { value.Binary }
        key_plan = OrderKeyPlan(source: OrderExpression(term.expr), collation: coll, direction: direction, nulls: nulls)
      }
    }
    keys += [key_plan]
    sort_keys += [sort.SortKey(column: columns.len() + term_index, collation: key_plan.collation, direction: direction, nulls: nulls)]
    term_index += 1
  }
  Ok(OrderCompiled(keys: keys, sort_keys: sort_keys))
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

proc dispatch_function(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[value.Value?, failure.DbError] {
  function_dispatch.call(name, args, facts)
}

proc no_subquery(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported"))
}

proc evaluate_constant(expr: ast.Expr, ctx: CompileContext) -> Result[value.Value, failure.DbError] {
  let scope = empty_scope()
  let env = relation.Env(scopes: [scope], rows: [[]], parameters: ctx.parameters, facts: ctx.facts, limits: ctx.limits)
  let operand = rel_expr.evaluate(expr, env, dispatch_function, no_subquery)?
  Ok(operand.value)
}

proc compile_limits(ctx: CompileContext, select: ast.Select) -> Result[LimitsCompiled, failure.DbError] {
  var limit_value = -1
  var offset_value = 0
  if select.limit != null {
    let limit_expr = select.limit ?? ast.Literal(value.SqlNull)
    let empty: List[AliasBinding] = []
    let _ = validate_expr(limit_expr, [empty_scope()], empty)?
    let limit_raw = evaluate_constant(limit_expr, ctx)?
    let limit_number = limit_integer(limit_raw)?
    if limit_number >= 0 { limit_value = limit_number } else { limit_value = -1 }
  }
  if select.offset != null {
    let offset_expr = select.offset ?? ast.Literal(value.SqlNull)
    let empty: List[AliasBinding] = []
    let _ = validate_expr(offset_expr, [empty_scope()], empty)?
    let offset_raw = evaluate_constant(offset_expr, ctx)?
    let offset_number = limit_integer(offset_raw)?
    if offset_number > 0 { offset_value = offset_number } else { offset_value = 0 }
  }
  Ok(LimitsCompiled(limit: limit_value, offset: offset_value))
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
  for row in rows {
    for expr in row {
      let _ = validate_expr(expr, scopes, [])?
    }
  }
  var columns: List[ColumnMeta] = []
  var index = 0
  while index < width {
    let position = index + 1
    columns += [ColumnMeta(name: f"column{position}", affinity: value.NoAffinity, collation: value.Binary)]
    index += 1
  }
  let none: List[AliasBinding] = []
  Ok(QueryPlan(
    columns: columns,
    output: [],
    source: PlanNone,
    source_scope: empty_scope(),
    source_env: make_env_split(empty_scope()),
    values_rows: rows,
    filter: null,
    where_aliases: none,
    where_alias_scope: empty_scope(),
    distinct: false,
    order_keys: [],
    sort_keys: [],
    sort_limit: -1,
    limit: -1,
    offset: 0,
    order_aliases: none,
    order_alias_scope: empty_scope(),
    parameters: ctx.parameters,
    facts: ctx.facts,
    limits: ctx.limits,
    max_payload: ctx.max_payload,
    snapshot: ctx.snapshot,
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

proc compile_view_source(ctx: CompileContext, view: schema.View, alias: Str?, view_stack: List[Str]) -> Result[CompiledSource, failure.DbError] {
  let key = ascii_fold(view.name)
  if contains_str(view_stack, key) {
    return Err(failure.DbError.Sql(message: "view " + view.name + " is circularly defined"))
  }
  if view_stack.len() >= ctx.limits.expression_depth {
    return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "view nesting exceeds the expression depth limit"))
  }
  let inner = compile_select_with(ctx, view.definition.select, view_stack + [key])?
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
  let compiled = CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseView(BaseViewData(inner: inner)), star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)])
  Ok(compiled)
}

proc compile_table_source(ctx: CompileContext, ts: ast.TableSource, view_stack: List[Str]) -> Result[CompiledSource, failure.DbError] {
  let reference = ts.table
  let schema_name = reference.schema
  let display = if schema_name != null {
    (schema_name ?? "") + "." + reference.name
  } else {
    reference.name
  }
  if schema_name != null and !ident_eq(schema_name ?? "", "main") {
    return Err(failure.DbError.Sql(message: "no such table: " + display))
  }
  let key = ascii_fold(reference.name)
  var choice = ChoiceNone
  match ctx.schema.tables.get(key) {
    Ok(table) => { choice = ChoiceTable(table) },
    Err(_) => {
      match ctx.schema.views.get(key) {
        Ok(view) => { choice = ChoiceView(view) },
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
                  Ok(view) => { choice = ChoiceView(view) },
                  Err(_) => {}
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
      Ok(CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseTable(BaseTableData(table: table)), star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)]))
    },
    ChoiceView(view) => {
      check_view_hint(ts.hint)?
      compile_view_source(ctx, view, ts.alias, view_stack)
    },
    ChoiceSystem => {
      check_view_hint(ts.hint)?
      let source_name = if ts.alias != null { ts.alias ?? reference.name } else { reference.name }
      let scope = system_scope(source_name)
      let entries = scope_star_entries(scope, source_name)
      Ok(CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseSystem, star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)]))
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

proc compile_function_source(ctx: CompileContext, fs: ast.FunctionSource, left_scope: relation.Scope?) -> Result[CompiledSource, failure.DbError] {
  let key = ascii_fold(fs.name.name)
  if key == "json_each" {
    if fs.args.len() > 2 {
      return Err(failure.DbError.Sql(message: "too many arguments on json_each() - max 2"))
    }
    let arg_scopes: List[relation.Scope] = if left_scope != null { [left_scope ?? empty_scope()] } else { [] }
    for arg in fs.args {
      let _ = validate_expr(arg, arg_scopes, [])?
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
    let info = FunctionPlan(name: "json_each", args: fs.args, source_name: source_name, correlated: correlated)
    return Ok(CompiledSource(scope: scope, display_names: scope_display_names(scope), needs_unique: false_flags(scope.columns.len()), has_right_full: false, source_name: source_name, base: BaseFunction(info), star_all: entries, star_sources: [join_layout.StarSource(source: source_name, entries: entries)]))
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
    BaseView(info) => PlanView(info.inner),
    BaseFunction(info) => PlanFunction(info),
    BaseJoin(info) => PlanJoin(info),
  }
}

proc compile_join_source(ctx: CompileContext, join: ast.JoinSource, view_stack: List[Str], as_right_operand: Bool) -> Result[CompiledSource, failure.DbError] {
  if join.alias != null {
    return Err(failure.DbError.Unsupported(feature: "aliased parenthesized join", message: "an alias on a parenthesized join is not supported"))
  }
  if join.natural and (join.on != null or join.using_columns.len() > 0) {
    return Err(failure.DbError.Sql(message: "a NATURAL join may not have an ON or USING clause"))
  }
  let left = compile_source(ctx, join.left, view_stack, null)?
  let right = compile_source(ctx, join.right, view_stack, left.scope)?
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
  if join.on != null {
    let on_expr = join.on ?? ast.Literal(value.SqlNull)
    let _ = validate_expr(on_expr, [layout.scope], [])?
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
  let plan = JoinPlan(kind: join.kind, layout: layout, left: left_plan, right: right_plan, left_scope: left.scope, right_scope: right.scope, left_env: make_env_split(left.scope), on_env: make_env_split(layout.scope), on: join.on, using_scope: using_plan.scope, using_expr: using_plan.expr, right_correlated: right_correlated)
  Ok(CompiledSource(scope: layout.scope, display_names: layout.display_names, needs_unique: layout.needs_unique, has_right_full: current_right_full or left.has_right_full or right.has_right_full, source_name: null, base: BaseJoin(plan), star_all: layout.star_all, star_sources: layout.star_sources))
}

proc compile_source(ctx: CompileContext, source: ast.Source?, view_stack: List[Str], left_scope: relation.Scope?) -> Result[CompiledSource, failure.DbError] {
  if source == null {
    return Ok(CompiledSource(scope: empty_scope(), display_names: [], needs_unique: [], has_right_full: false, source_name: null, base: BaseNone, star_all: [], star_sources: []))
  }
  match source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex)) {
    ast.FromTable(ts) => compile_table_source(ctx, ts, view_stack),
    ast.FromSelect(_) => Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries in FROM are not supported")),
    ast.FromFunction(fs) => compile_function_source(ctx, fs, left_scope),
    ast.FromJoin(join) => compile_join_source(ctx, join, view_stack, left_scope != null),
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

proc compile_core(ctx: CompileContext, select: ast.Select, core: ast.SelectCore, view_stack: List[Str]) -> Result[QueryPlan, failure.DbError] {
  if core.group_by.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "group by", message: "GROUP BY is not supported"))
  }
  if core.having != null {
    return Err(failure.DbError.Unsupported(feature: "having", message: "HAVING is not supported"))
  }
  if core.windows.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "named window", message: "WINDOW clause is not supported"))
  }
  let source = compile_source(ctx, core.source, view_stack, null)?
  let output = compile_output(ctx, source, core.columns)?
  var needed_where: List[Int] = []
  if core.filter != null {
    needed_where = validate_expr(core.filter ?? ast.Literal(value.SqlNull), [source.scope], output.aliases)?
  }
  var where_aliases: List[AliasBinding] = []
  for binding in output.aliases {
    if contains_int(needed_where, binding.output_index) {
      where_aliases += [binding]
    }
  }
  let where_alias_scope = alias_scope_of(where_aliases)
  let order_alias_scope = alias_scope_of(output.aliases)
  let order = compile_order(select.order_by, source.scope, output.columns, output.aliases, order_alias_scope, output.named_outputs)?
  let limits = compile_limits(ctx, select)?
  let cap = if limits.limit < 0 {
    -1
  } else if limits.offset > 9223372036854775807 - limits.limit {
    9223372036854775807
  } else {
    limits.offset + limits.limit
  }
  let source_plan = match source.base {
    BaseNone => PlanNone,
    BaseTable(info) => {
      var found_seek: Int? = null
      if core.filter != null {
        found_seek = seek_from_filter(core.filter ?? ast.Literal(value.SqlNull), info.table, source.scope, ctx.parameters)
      }
      PlanTable(TableSourcePlan(table: info.table, seek_rowid: found_seek))
    },
    BaseSystem => PlanSystem,
    BaseView(info) => PlanView(info.inner),
    BaseFunction(info) => PlanFunction(info),
    BaseJoin(info) => PlanJoin(info),
  }
  Ok(QueryPlan(
    columns: output.columns,
    output: output.items,
    source: source_plan,
    source_scope: source.scope,
    source_env: make_env_split(source.scope),
    values_rows: null,
    filter: core.filter,
    where_aliases: where_aliases,
    where_alias_scope: where_alias_scope,
    distinct: core.distinct,
    order_keys: order.keys,
    sort_keys: order.sort_keys,
    sort_limit: cap,
    limit: limits.limit,
    offset: limits.offset,
    order_aliases: output.aliases,
    order_alias_scope: order_alias_scope,
    parameters: ctx.parameters,
    facts: ctx.facts,
    limits: ctx.limits,
    max_payload: ctx.max_payload,
    snapshot: ctx.snapshot,
  ))
}

proc compile_select_with(ctx: CompileContext, select: ast.Select, view_stack: List[Str]) -> Result[QueryPlan, failure.DbError] {
  if select.with_clause != null {
    return Err(failure.DbError.Unsupported(feature: "common table expression", message: "WITH is not supported"))
  }
  match select.body {
    ast.Core(core) => compile_core(ctx, select, core, view_stack),
    ast.Values(rows) => compile_values(ctx, select, rows),
    ast.Compound(_, _, _) => Err(failure.DbError.Unsupported(feature: "compound select", message: "compound SELECT is not supported")),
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

pure runtime_of(plan: QueryPlan) -> SourceRuntime {
  SourceRuntime(snapshot: plan.snapshot, max_payload: plan.max_payload, parameters: plan.parameters, facts: plan.facts, limits: plan.limits)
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
    let env = relation.Env(scopes: [plan.using_scope], rows: [values], parameters: runtime.parameters, facts: runtime.facts, limits: runtime.limits)
    let operand = rel_expr.evaluate(plan.using_expr ?? ast.Literal(value.SqlNull), env, dispatch_function, no_subquery)?
    if arithmetic.truth_of(operand.value) != value.IsTrue {
      return Ok(false)
    }
  }
  if plan.on != null {
    let env_rows = env_split_rows(plan.on_env, combined_row)
    let env = relation.Env(scopes: plan.on_env.scopes, rows: env_rows, parameters: runtime.parameters, facts: runtime.facts, limits: runtime.limits)
    let operand = rel_expr.evaluate(plan.on ?? ast.Literal(value.SqlNull), env, dispatch_function, no_subquery)?
    if arithmetic.truth_of(operand.value) != value.IsTrue {
      return Ok(false)
    }
  }
  Ok(true)
}

stream function_rows(info: FunctionPlan, runtime: SourceRuntime, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  if info.name == "json_each" and info.args.len() > 0 {
    let env = relation.Env(scopes: outer_scopes, rows: outer_rows, parameters: runtime.parameters, facts: runtime.facts, limits: runtime.limits)
    let input = rel_expr.evaluate(info.args[0], env, dispatch_function, no_subquery)?
    var path_value: value.Value = value.SqlText(bytes.from_text("$"))
    if info.args.len() == 2 {
      let path_operand = rel_expr.evaluate(info.args[1], env, dispatch_function, no_subquery)?
      path_value = path_operand.value
    }
    var rowid = 0
    for row in fn_json.each(input.value, path_value) {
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

stream source_plan_rows(sp: SourcePlan, runtime: SourceRuntime, outer_scopes: List[relation.Scope], outer_rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  match sp {
    PlanNone => {
      let empty: List[value.Value] = []
      yield empty
    },
    PlanTable(info) => {
      if info.seek_rowid != null {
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
    PlanView(inner) => {
      for row in execute_plan(inner) {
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

stream source_rows(plan: QueryPlan) -> Stream[List[value.Value]] {
  for row in source_plan_rows(plan.source, runtime_of(plan), [], []) {
    yield row
  }
}

stream filter_rows(rows: Stream[List[value.Value]], plan: QueryPlan) -> Stream[List[value.Value]] {
  if plan.filter == null {
    for row in rows {
      yield row
    }
  } else {
    let filter_expr = plan.filter ?? ast.Literal(value.SqlNull)
    for row in rows {
      var passed = false
      let split_rows = env_split_rows(plan.source_env, row)
      if plan.where_aliases.len() == 0 {
        let env = relation.Env(scopes: plan.source_env.scopes, rows: split_rows, parameters: plan.parameters, facts: plan.facts, limits: plan.limits)
        let operand = rel_expr.evaluate(filter_expr, env, dispatch_function, no_subquery)?
        passed = arithmetic.truth_of(operand.value) == value.IsTrue
      } else {
        var alias_values: List[value.Value] = []
        for binding in plan.where_aliases {
          alias_values += [evaluate_output(plan.output[binding.output_index], row, plan)?]
        }
        let scopes = plan.source_env.scopes + [plan.where_alias_scope]
        let env = relation.Env(scopes: scopes, rows: split_rows + [alias_values], parameters: plan.parameters, facts: plan.facts, limits: plan.limits)
        let operand = rel_expr.evaluate(filter_expr, env, dispatch_function, no_subquery)?
        passed = arithmetic.truth_of(operand.value) == value.IsTrue
      }
      if passed {
        yield row
      }
    }
  }
}

proc evaluate_output(item: OutputItem, source_row: List[value.Value], plan: QueryPlan) -> Result[value.Value, failure.DbError] {
  match item.source {
    OutputColumn(index) => Ok(source_row[index]),
    OutputCompute(expr) => {
      let env_rows = env_split_rows(plan.source_env, source_row)
      let env = relation.Env(scopes: plan.source_env.scopes, rows: env_rows, parameters: plan.parameters, facts: plan.facts, limits: plan.limits)
      let operand = rel_expr.evaluate(expr, env, dispatch_function, no_subquery)?
      Ok(operand.value)
    },
  }
}

stream project_rows(rows: Stream[List[value.Value]], plan: QueryPlan) -> Stream[List[value.Value]] {
  for row in rows {
    var output: List[value.Value] = []
    for item in plan.output {
      output += [evaluate_output(item, row, plan)?]
    }
    yield output
  }
}

pure order_alias_values(output: List[value.Value], plan: QueryPlan) -> List[value.Value] {
  var values: List[value.Value] = []
  for binding in plan.order_aliases {
    values += [output[binding.output_index]]
  }
  values
}

proc evaluate_order_key(key: OrderKeyPlan, output: List[value.Value], source_row: List[value.Value], plan: QueryPlan) -> Result[value.Value, failure.DbError] {
  match key.source {
    OrderOutput(index) => Ok(output[index]),
    OrderExpression(expr) => {
      let split_rows = env_split_rows(plan.source_env, source_row)
      if plan.order_aliases.len() > 0 {
        let alias_values = order_alias_values(output, plan)
        let scopes = [plan.order_alias_scope] + plan.source_env.scopes
        let env = relation.Env(scopes: scopes, rows: [alias_values] + split_rows, parameters: plan.parameters, facts: plan.facts, limits: plan.limits)
        let operand = rel_expr.evaluate(expr, env, dispatch_function, no_subquery)?
        Ok(operand.value)
      } else {
        let env = relation.Env(scopes: plan.source_env.scopes, rows: split_rows, parameters: plan.parameters, facts: plan.facts, limits: plan.limits)
        let operand = rel_expr.evaluate(expr, env, dispatch_function, no_subquery)?
        Ok(operand.value)
      }
    },
  }
}

stream extended_rows(rows: Stream[List[value.Value]], plan: QueryPlan) -> Stream[List[value.Value]] {
  for row in rows {
    var output: List[value.Value] = []
    for item in plan.output {
      output += [evaluate_output(item, row, plan)?]
    }
    var extended = output
    for key in plan.order_keys {
      extended += [evaluate_order_key(key, output, row, plan)?]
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

stream execute_values(plan: QueryPlan) -> Stream[List[value.Value]] {
  let rows = plan.values_rows ?? []
  let scope = empty_scope()
  for expr_row in rows {
    var values: List[value.Value] = []
    for expr in expr_row {
      let env = relation.Env(scopes: [scope], rows: [[]], parameters: plan.parameters, facts: plan.facts, limits: plan.limits)
      let operand = rel_expr.evaluate(expr, env, dispatch_function, no_subquery)?
      values += [operand.value]
    }
    yield values
  }
}

stream execute_plan(plan: QueryPlan) -> Stream[List[value.Value]] {
  if plan.values_rows != null {
    yield @execute_values(plan)
  } else {
    let filtered = filter_rows(source_rows(plan), plan)
    let collations = column_collations(plan)
    if plan.order_keys.len() == 0 {
      if plan.distinct {
        let projected = project_rows(filtered, plan)
        let unique = sort.distinct(projected, collations, plan.limits)
        yield @take_rows(unique, plan.offset, plan.limit)
      } else {
        let projected = project_rows(filtered, plan)
        yield @take_rows(projected, plan.offset, plan.limit)
      }
    } else {
      let extended = extended_rows(filtered, plan)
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

## Runs one SELECT over one or more joined tables, views, sqlite_schema, table-valued json_each, no table or VALUES and returns its pulled cursor. Column names and number of columns are known before any row is read; the row stream reads one snapshot lazily and is unaffected by later changes.
export proc run_select(connection: conn.Connection, select: ast.Select, parameters: List[value.Value]) -> Result[conn.Cursor, failure.DbError] {
  let now_ms = time.now()
  let facts = relation.Facts(last_rowid: connection.last_rowid, changes: connection.changes, total_changes: connection.total_changes, now_ms: now_ms)
  let max_payload = connection.limits.sql_bytes + connection.limits.value_bytes + 4096
  let ctx = CompileContext(schema: connection.schema, snapshot: connection.snapshot, parameters: parameters, facts: facts, limits: connection.limits, max_payload: max_payload)
  let plan = compile_select_with(ctx, select, [])?
  var names: List[Str] = []
  for column in plan.columns {
    names += [column.name]
  }
  Ok(conn.Cursor(columns: names, rows: execute_plan(plan)))
}
