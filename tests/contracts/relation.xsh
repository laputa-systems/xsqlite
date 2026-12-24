use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.transaction
use src.contracts.value

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000, sql_bytes: 1000, expression_depth: 10, compound_terms: 10, columns: 10, parameters: 10, trigger_depth: 10, dirty_pages: 10, sort_rows: 10)
}

pure env_with(rows: List[List[value.Value]]) -> relation.Env {
  let column = relation.ScopeColumn(source: "t", name: "a", affinity: value.IntegerAffinity, collation: value.Binary, hidden: false, rowid: false)
  relation.Env(scopes: [relation.Scope(columns: [column])], rows: rows, parameters: [], facts: relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0), limits: limits())
}

proc first_row(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  if row_limit < 1 { return Ok([]) }
  Ok([outer.rows[0]])
}

proc through_runner(runner: relation.QueryRunner, outer: relation.Env, row_limit: Int) -> Result[Int, failure.DbError] {
  let core = ast.Core(ast.SelectCore(distinct: false, columns: [ast.AllColumns], source: null, filter: null, group_by: [], having: null, windows: []))
  let select = ast.Select(with_clause: null, body: core, order_by: [], limit: null, offset: null)
  Ok(runner(select, outer, row_limit)?.len())
}

test a_nested_query_reads_the_enclosing_row_through_a_supplied_runner {
  let outer = env_with([[value.SqlInt(7)]])
  assert through_runner(first_row, outer, 1)? == 1, "the runner returns the enclosing row"
  assert through_runner(first_row, outer, 0)? == 0, "the row limit reaches the runner"
}
