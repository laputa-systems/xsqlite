##! Table-row expression evaluation shared by CHECK constraints, partial index predicates, expression index keys and the DML write paths: a table's column scope with its implicit rowid, and expression evaluation over one row with the scalar, date and JSON functions and no subqueries.

use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.rel.expr as rel_expr
use src.rel.query.functions as function_dispatch
use src.rel.value.arithmetic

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

## The affinity a column reads for comparisons and assignment; a STRICT table's ANY column has BLOB affinity.
export pure column_affinity(table: schema.Table, column: schema.Column) -> value.Affinity {
  if table.body.strict {
    let declared = column.definition.declared_type ?? ""
    if ascii_fold(declared) == "any" {
      return value.BlobAffinity
    }
  }
  column.affinity
}

## The scope of one table's columns plus the implicit rowid column a rowid table exposes.
export pure table_scope(table: schema.Table, source_name: Str) -> relation.Scope {
  var columns: List[relation.ScopeColumn] = []
  for column in table.columns {
    columns += [relation.ScopeColumn(source: source_name, name: column.definition.name, affinity: column_affinity(table, column), collation: column.collation, hidden: column.hidden, rowid: false)]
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

## Extends a row's values with the implicit rowid a rowid table's scope holds last.
export pure extended_row(values: List[value.Value], rowid: Int?, without_rowid: Bool) -> List[value.Value] {
  if without_rowid { return values }
  var out = values
  out += [value.SqlInt(rowid ?? 0)]
  out
}

## The synthetic primary-key index of a WITHOUT ROWID table, which shares the table's root page.
export proc synthetic_primary(table: schema.Table) -> Result[schema.Index, failure.DbError> {
  for candidate in table.indexes {
    if candidate.automatic and candidate.root_page == table.root_page {
      return Ok(candidate)
    }
  }
  Err(failure.DbError.Corrupt(page: table.root_page, message: f"WITHOUT ROWID table {table.name} has no primary key index"))
}

proc no_subquery(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Err(failure.DbError.Unsupported(feature: "subquery", message: "subqueries are not supported"))
}

## Evaluates an expression over one row of a table, with the row's columns and implicit rowid in scope.
export proc eval_row_expr(table: schema.Table, source_name: Str, values: List[value.Value], rowid: Int?, expr: ast.Expr, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[relation.Operand, failure.DbError] {
  let scope = table_scope(table, source_name)
  let rows: List[List[value.Value]] = [extended_row(values, rowid, table.body.without_rowid)]
  let env = relation.Env(scopes: [scope], rows: rows, parameters: parameters, facts: facts, limits: limits)
  rel_expr.evaluate(expr, env, function_dispatch.call, no_subquery)
}

## True when a partial index's WHERE predicate holds for the row; a full index holds it for every row.
export proc index_applies(table: schema.Table, index: schema.Index, values: List[value.Value], rowid: Int?, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[Bool, failure.DbError] {
  let filter = index.filter
  if filter == null { return Ok(true) }
  let operand = eval_row_expr(table, table.name, values, rowid, filter ?? ast.Literal(value.SqlNull), parameters, facts, limits)?
  Ok(arithmetic.truth_of(operand.value) == value.IsTrue)
}

## The declared key values of an index for one row: each key column's value or the evaluated key expression.
export proc index_key_values(table: schema.Table, index: schema.Index, values: List[value.Value], rowid: Int?, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[List[value.Value], failure.DbError] {
  var out: List[value.Value] = []
  for key in index.keys {
    if key.column == null {
      let operand = eval_row_expr(table, table.name, values, rowid, key.expr, parameters, facts, limits)?
      out += [operand.value]
    } else {
      out += [values[key.column ?? 0]]
    }
  }
  Ok(out)
}

## The values an index stores for one row: each key column value or evaluated key expression, then the WITHOUT ROWID primary key columns the index does not already cover, or the rowid of a rowid table.
export proc index_entry(table: schema.Table, index: schema.Index, values: List[value.Value], rowid: Int?, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[List[value.Value], failure.DbError] {
  var out = index_key_values(table, index, values, rowid, parameters, facts, limits)?
  if !table.body.without_rowid {
    out += [value.SqlInt(rowid ?? 0)]
    return Ok(out)
  }
  let primary = synthetic_primary(table)?
  for pk_key in primary.keys {
    let pk_column = pk_key.column ?? -1
    var covered = false
    for existing in index.keys {
      if existing.column != null and (existing.column ?? -2) == pk_column and existing.collation == pk_key.collation {
        covered = true
      }
    }
    if !covered {
      out += [values[pk_column]]
    }
  }
  Ok(out)
}
