##! Native tests for SQLite statement parsing.

use src.contracts.ast
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 100, compound_terms: 100, columns: 100, parameters: 100, trigger_depth: 10, dirty_pages: 100, sort_rows: 100)
}

pure empty_parsed() -> ast.Parsed {
  ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
}

pure one(sql: Str) -> ast.Parsed {
  match parser.parse_next(sql, lim()) {
    Ok(maybe) => maybe ?? empty_parsed(),
    Err(_) => empty_parsed()
  }
}

pure sql_error(sql: Str) -> Str {
  match parser.parse_next(sql, lim()) {
    Ok(_) => "ok",
    Err(failure.DbError.Sql {message}) => message,
    Err(failure.DbError.Unsupported {feature, ..}) => "unsupported:" + feature,
    Err(_) => "other"
  }
}

pure unsupported_feature(sql: Str) -> Str {
  match parser.parse_next(sql, lim()) {
    Err(failure.DbError.Unsupported {feature, ..}) => feature,
    else => "none"
  }
}

pure str_opt(value: Str?) -> Str {
  value ?? ""
}

test parser_cursor_and_tail {
  match parser.parse_next("  -- comment\n ; ; /* x */ ", lim()) {
    Ok(maybe) => assert maybe == null, "trivia only is null",
    Err(_) => assert false, "trivia only"
  }
  let first = one("SELECT 1; SELECT 2")
  assert first.text == "SELECT 1", "statement source text"
  assert first.tail == " SELECT 2", "tail keeps remaining text"
  match first.statement {
    ast.Query(_) => assert true, "query statement",
    else => assert false, "query statement"
  }
  let second = one("SELECT 1")
  assert second.text == "SELECT 1", "no semicolon text"
  assert second.tail == "", "no semicolon tail"
}

test parser_parameter_names {
  let parsed = one("SELECT ?, :a, ?3, @b, $c, :a")
  assert parsed.parameter_names.len() == 5, "five binding indexes"
  assert parsed.parameter_names[0] == null, "anonymous hole is null"
  assert str_opt(parsed.parameter_names[1]) == ":a", "named colon"
  assert parsed.parameter_names[2] == null, "numbered parameter name is null"
  assert str_opt(parsed.parameter_names[3]) == "@b", "named at"
  assert str_opt(parsed.parameter_names[4]) == "$c", "named dollar"
  match parsed.statement {
    ast.Query(query) => match query.body {
      ast.Core(core) => {
        assert core.columns.len() == 6, "six result columns"
      },
      else => assert false, "core query"
    },
    else => assert false, "query"
  }
}

test parser_attach_detach {
  let attach = one("ATTACH DATABASE ':memory:' AS aux")
  match attach.statement {
    ast.Attach(item) => {
      assert item.name == "aux", "attach schema name"
      match item.file {
        ast.Literal(value.SqlText(data)) => assert (data.utf8() ?? "") == ":memory:", "attach file text",
        else => assert false, "attach file literal"
      }
    },
    else => assert false, "attach statement",
  }
  let attach_null = one("ATTACH 'x' AS NULL")
  match attach_null.statement {
    ast.Attach(item) => assert item.name == "", "attach schema named null is empty",
    else => assert false, "attach null statement",
  }
  let detach = one("DETACH DATABASE aux")
  match detach.statement {
    ast.Detach(name) => assert name == "aux", "detach schema name",
    else => assert false, "detach statement",
  }
  let detach_null = one("DETACH DATABASE NULL")
  match detach_null.statement {
    ast.Detach(name) => assert name == "", "detach schema named null is empty",
    else => assert false, "detach null statement",
  }
  assert sql_error("ATTACH 'x'") == "incomplete input", "attach needs AS"
}

test parser_unsupported_statements {
  assert unsupported_feature("EXPLAIN SELECT 1") == "EXPLAIN", "explain unsupported"
  assert unsupported_feature("EXPLAIN QUERY PLAN SELECT 1") == "EXPLAIN", "explain query plan"
  assert sql_error("EXPLAIN") == "incomplete input", "explain needs a statement"
}

test parser_reindex {
  let bare = one("REINDEX")
  match bare.statement {
    ast.Reindex(target) => {
      assert target.schema == null and target.name == null, "bare reindex rebuilds every database"
    },
    else => assert false, "bare reindex statement",
  }
  let named = one("REINDEX t1i1")
  match named.statement {
    ast.Reindex(target) => {
      assert target.schema == null, "unqualified reindex has no schema qualifier"
      assert str_opt(target.name) == "t1i1", "reindex object name"
    },
    else => assert false, "named reindex statement",
  }
  let qualified = one("REINDEX main.t")
  match qualified.statement {
    ast.Reindex(target) => {
      assert str_opt(target.schema) == "main", "reindex schema qualifier"
      assert str_opt(target.name) == "t", "qualified reindex name"
    },
    else => assert false, "qualified reindex statement",
  }
  let quoted = one("REINDEX \"my table\"")
  match quoted.statement {
    ast.Reindex(target) => {
      assert target.schema == null, "quoted reindex has no schema qualifier"
      assert str_opt(target.name) == "my table", "quoted reindex name"
    },
    else => assert false, "quoted reindex statement",
  }
  assert sql_error("REINDEX table") == "near \"table\": syntax error", "reindex rejects a reserved word"
  assert sql_error("REINDEX a.b.c") == "near \".\": syntax error", "reindex takes at most two name parts"
  assert sql_error("REINDEX t extra") == "near \"extra\": syntax error", "reindex rejects extra tokens"
}

test parser_analyze {
  let bare = one("ANALYZE")
  match bare.statement {
    ast.Analyze(target) => {
      assert target.schema == null and target.name == null, "bare analyze targets every database"
    },
    else => assert false, "bare analyze statement",
  }
  let named_database = one("ANALYZE main")
  match named_database.statement {
    ast.Analyze(target) => {
      assert target.schema == null, "database target has no schema qualifier"
      assert str_opt(target.name) == "main", "database target name"
    },
    else => assert false, "database analyze statement",
  }
  let qualified = one("ANALYZE main.t")
  match qualified.statement {
    ast.Analyze(target) => {
      assert str_opt(target.schema) == "main", "analyze schema qualifier"
      assert str_opt(target.name) == "t", "analyze table name"
    },
    else => assert false, "qualified analyze statement",
  }
  let table = one("ANALYZE \"my table\"")
  match table.statement {
    ast.Analyze(target) => {
      assert target.schema == null, "quoted table has no schema qualifier"
      assert str_opt(target.name) == "my table", "quoted analyze table name"
    },
    else => assert false, "quoted analyze statement",
  }
  assert sql_error("ANALYZE main.t extra") == "near \"extra\": syntax error", "analyze rejects extra tokens"
}

test parser_syntax_errors {
  assert sql_error("SELEC 1") == "near \"SELEC\": syntax error", "unknown leading word"
  assert sql_error("SELECT 1 FROM") == "incomplete input", "missing table"
  assert sql_error("SELECT 'a") == "unrecognized token: \"'a\"", "unterminated string"
  assert sql_error("SELECT 1 2") == "near \"2\": syntax error", "extra token"
  assert sql_error("SELECT CAST(a AS (10, 2))") == "near \"(\": syntax error", "cast type needs a name"
  let split = one("SELECT 1; SELECT 2 extra extra")
  assert sql_error(split.tail) == "near \"extra\": syntax error", "error in tail when parsed"
}

test parser_select_shapes {
  let parsed = one("SELECT DISTINCT a AS x, t.*, * FROM a, b LEFT JOIN c USING (id) WHERE a = 1 GROUP BY a HAVING count(*) > 0 WINDOW w AS (PARTITION BY a ORDER BY a DESC NULLS FIRST ROWS BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE TIES) ORDER BY a LIMIT 10 OFFSET 5")
  match parsed.statement {
    ast.Query(query) => {
      match query.body {
        ast.Core(core) => {
          assert core.distinct, "distinct"
          assert core.columns.len() == 3, "three outputs"
          match core.columns[0] {
            ast.Output(out) => {
              assert out.alias != null and (out.alias ?? "") == "x", "alias"
              assert out.source_text == "a", "column source text"
            },
            else => assert false, "output column"
          }
          match core.columns[1] {
            ast.TableColumns(name) => assert name == "t", "table columns",
            else => assert false, "table columns"
          }
          match core.columns[2] {
            ast.AllColumns => assert true, "all columns",
            else => assert false, "all columns"
          }
          match core.source {
            null => assert false, "source present",
            else => ()
          }
          let source = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
          match source {
            ast.FromJoin(join) => {
              assert join.kind == ast.LeftJoin, "left join"
              match join.right {
                ast.FromJoin(inner) => {
                  assert inner.kind == ast.CrossJoin, "comma is cross join"
                },
                else => ()
              }
              match join.using_columns.len() {
                1 => assert join.using_columns[0] == "id", "using column",
                else => assert false, "using count"
              }
            },
            else => assert false, "join source"
          }
          assert core.group_by.len() == 1, "group by"
          assert core.having != null, "having"
          assert core.windows.len() == 1, "named window"
          assert core.windows[0].spec.order_by.len() == 1, "window order by"
          assert core.windows[0].spec.order_by[0].descending, "window descending"
          assert core.windows[0].spec.order_by[0].nulls_first != null and (core.windows[0].spec.order_by[0].nulls_first ?? false), "window nulls first"
          match core.windows[0].spec.frame {
            null => assert false, "window frame",
            else => ()
          }
          let frame = core.windows[0].spec.frame ?? ast.Frame(unit: ast.Rows, start: ast.CurrentRow, end: ast.CurrentRow, exclude: ast.ExcludeNoOthers)
          assert frame.unit == ast.Rows and frame.exclude == ast.ExcludeTies, "frame unit and exclude"
        },
        else => assert false, "core"
      }
      assert query.order_by.len() == 1, "order by"
      assert !query.order_by[0].descending, "ascending ordering"
      assert query.order_by[0].nulls_first == null, "default null placement is null"
      assert query.limit != null and query.offset != null, "limit and offset"
    },
    else => assert false, "query"
  }
  let limited = one("SELECT 1 LIMIT 5, 10")
  match limited.statement {
    ast.Query(query) => {
      let limit_expr = query.limit ?? ast.Literal(value.SqlNull)
      match limit_expr {
        ast.Literal(value.SqlInt(v)) => assert v == 10, "comma form limit is second",
        else => assert false, "comma limit"
      }
      let offset_expr = query.offset ?? ast.Literal(value.SqlNull)
      match offset_expr {
        ast.Literal(value.SqlInt(v)) => assert v == 5, "comma form offset is first",
        else => assert false, "comma offset"
      }
    },
    else => assert false, "comma limit query"
  }
}

test parser_compound_and_ctes {
  match one("SELECT 1 UNION SELECT 2 UNION ALL SELECT 3 INTERSECT SELECT 4 EXCEPT SELECT 5").statement {
    ast.Query(query) => match query.body {
      ast.Compound(ast.Except, _, _) => assert true, "left associative compound",
      else => assert false, "compound"
    },
    else => assert false, "query"
  }
  match one("WITH RECURSIVE c(x) AS NOT MATERIALIZED (SELECT 1), d AS MATERIALIZED (VALUES (2)) SELECT * FROM c").statement {
    ast.Query(query) => {
      match query.with_clause {
        null => assert false, "with clause",
        else => ()
      }
      let clause = query.with_clause ?? ast.WithClause(recursive: false, tables: [])
      assert clause.recursive, "recursive"
      assert clause.tables.len() == 2, "two CTEs"
      assert clause.tables[0].materialize == ast.NotMaterialized, "not materialized"
      assert clause.tables[1].materialize == ast.Materialized, "materialized"
      assert clause.tables[0].columns.len() == 1 and clause.tables[0].columns[0] == "x", "CTE columns"
    },
    else => assert false, "with query"
  }
}

test parser_join_forms {
  let parsed = one("SELECT 1 FROM (a JOIN b ON a.x = b.x) JOIN (c, d) ON 1")
  match parsed.statement {
    ast.Query(query) => match query.body {
      ast.Core(core) => {
        let source = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
        match source {
          ast.FromJoin(join) => assert join.kind == ast.InnerJoin, "outer join",
          else => assert false, "paren join"
        }
      },
      else => assert false, "core"
    },
    else => assert false, "query"
  }
  match one("SELECT 1 FROM (a JOIN b ON a.x = b.x) AS j").statement {
    ast.Query(query) => match query.body {
      ast.Core(core) => {
        let source = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
        match source {
          ast.FromJoin(join) => assert join.alias != null and (join.alias ?? "") == "j", "aliased join",
          else => assert false, "aliased join source"
        }
      },
      else => assert false, "aliased join core"
    },
    else => assert false, "aliased join query"
  }
  match one("SELECT 1 FROM (a JOIN b ON a.x = b.x) j").statement {
    ast.Query(query) => match query.body {
      ast.Core(core) => {
        let source = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
        match source {
          ast.FromJoin(join) => assert join.alias != null and (join.alias ?? "") == "j", "bare aliased join",
          else => assert false, "bare aliased join source"
        }
      },
      else => assert false, "bare aliased join core"
    },
    else => assert false, "bare aliased join query"
  }
  match one("SELECT 1 FROM ((a JOIN b ON 1) AS k) AS j").statement {
    ast.Query(query) => match query.body {
      ast.Core(core) => {
        let source = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
        match source {
          ast.FromJoin(join) => assert join.alias != null and (join.alias ?? "") == "j", "outer alias wins",
          else => assert false, "nested join source"
        }
      },
      else => assert false, "nested join core"
    },
    else => assert false, "nested join query"
  }
  match one("SELECT 1 FROM (a) AS x").statement {
    ast.Query(query) => match query.body {
      ast.Core(core) => {
        let source = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
        match source {
          ast.FromTable(table) => assert table.alias != null and (table.alias ?? "") == "x", "parenthesized table alias",
          else => assert false, "parenthesized table source"
        }
      },
      else => assert false, "parenthesized table core"
    },
    else => assert false, "parenthesized table query"
  }
}

test parser_vacuum {
  match one("VACUUM").statement {
    ast.RunVacuum(vacuum) => assert vacuum.schema == null and vacuum.into == null, "bare vacuum",
    else => assert false, "vacuum statement"
  }
  match one("VACUUM main").statement {
    ast.RunVacuum(vacuum) => {
      assert vacuum.schema != null and (vacuum.schema ?? "") == "main", "vacuum schema"
      assert vacuum.into == null, "vacuum without output"
    },
    else => assert false, "vacuum schema statement"
  }
  match one("VACUUM INTO ':memory:'").statement {
    ast.RunVacuum(vacuum) => {
      assert vacuum.schema == null, "vacuum into schema"
      let into = vacuum.into ?? ast.Literal(value.SqlNull)
      match into {
        ast.Literal(value.SqlText(name)) => assert (name.utf8() ?? "") == ":memory:", "vacuum output text",
        else => assert false, "vacuum output expression"
      }
    },
    else => assert false, "vacuum into statement"
  }
  match one("VACUUM main INTO 'backup.db'").statement {
    ast.RunVacuum(vacuum) => {
      assert vacuum.schema != null and (vacuum.schema ?? "") == "main", "vacuum schema with output"
      assert vacuum.into != null, "vacuum output"
    },
    else => assert false, "vacuum schema into statement"
  }
  match one("VACUUM \"main\"").statement {
    ast.RunVacuum(vacuum) => assert vacuum.schema != null and (vacuum.schema ?? "") == "main", "quoted vacuum schema",
    else => assert false, "quoted vacuum statement"
  }
  assert sql_error("VACUUM main.main") == "near \".\": syntax error", "vacuum rejects qualified schema"
  assert sql_error("VACUUM main extra") == "near \"extra\": syntax error", "vacuum rejects extra token"
  assert sql_error("VACUUM INTO") == "incomplete input", "vacuum into needs output"
  assert sql_error("VACUUM main INTO") == "incomplete input", "vacuum schema into needs output"
  assert sql_error("VACUUM 1") == "near \"1\": syntax error", "vacuum rejects number"
  assert sql_error("VACUUM index") == "near \"index\": syntax error", "vacuum rejects reserved schema"
  assert sql_error("VACUUM NULL") == "near \"NULL\": syntax error", "vacuum rejects null schema"
  assert sql_error("VACUUM INTO 'a' INTO 'b'") == "near \"INTO\": syntax error", "vacuum rejects second into"
  assert sql_error("VACUUM INTO 'a' WHERE 1") == "near \"WHERE\": syntax error", "vacuum rejects where"
  assert sql_error("SELECT 1 FROM (a JOIN b ON 1) AS x INDEXED BY i") == "near \"INDEXED\": syntax error", "join alias rejects index hint"
  assert sql_error("SELECT 1 FROM (a JOIN b ON 1) AS join") == "near \"join\": syntax error", "join alias rejects keyword"
}

test parser_values_and_row_values {
  match one("VALUES (1, 2), (3, 4)").statement {
    ast.Query(query) => match query.body {
      ast.Values(rows) => assert rows.len() == 2 and rows[0].len() == 2, "values rows",
      else => assert false, "values body"
    },
    else => assert false, "values query"
  }
  match one("UPDATE t SET (a, b) = (1, 2)").statement {
    ast.UpdateRows(update) => {
      assert update.assignments.len() == 1, "one assignment"
      assert update.assignments[0].columns.len() == 2, "row value assignment columns"
    },
    else => assert false, "update row value"
  }
}

test parser_transactions_and_pragmas {
  match one("BEGIN IMMEDIATE TRANSACTION").statement {
    ast.Begin(ast.BeginImmediate) => assert true, "begin immediate",
    else => assert false, "begin"
  }
  match one("COMMIT TRANSACTION").statement {
    ast.Commit => assert true, "commit",
    else => assert false, "commit"
  }
  match one("END TRANSACTION").statement {
    ast.Commit => assert true, "end commits",
    else => assert false, "end"
  }
  match one("ROLLBACK").statement {
    ast.RollbackAll => assert true, "rollback all",
    else => assert false, "rollback"
  }
  match one("ROLLBACK TRANSACTION TO SAVEPOINT s1").statement {
    ast.RollbackTo(name) => assert name == "s1", "rollback to savepoint",
    else => assert false, "rollback to"
  }
  match one("SAVEPOINT s1").statement {
    ast.Savepoint(name) => assert name == "s1", "savepoint",
    else => assert false, "savepoint"
  }
  match one("RELEASE SAVEPOINT s1").statement {
    ast.Release(name) => assert name == "s1", "release",
    else => assert false, "release"
  }
  match one("PRAGMA main.foreign_keys = ON").statement {
    ast.RunPragma(pragma) => {
      assert pragma.schema != null and (pragma.schema ?? "") == "main", "pragma schema"
      assert pragma.name == "foreign_keys", "pragma name"
      assert pragma.argument != null, "pragma argument"
      let argument = pragma.argument ?? ast.Literal(value.SqlNull)
      match argument {
        ast.Column(ref) => assert ref.name == "ON", "pragma keyword value",
        else => assert false, "pragma value shape"
      }
    },
    else => assert false, "pragma"
  }
  match one("PRAGMA integrity_check(10)").statement {
    ast.RunPragma(pragma) => {
      assert pragma.schema == null and pragma.name == "integrity_check", "pragma without schema"
      let argument = pragma.argument ?? ast.Literal(value.SqlNull)
      match argument {
        ast.Literal(value.SqlInt(v)) => assert v == 10, "pragma numeric argument",
        else => assert false, "pragma numeric"
      }
    },
    else => assert false, "pragma call form"
  }
  match one("PRAGMA cache_size = -2000").statement {
    ast.RunPragma(pragma) => {
      let argument = pragma.argument ?? ast.Literal(value.SqlNull)
      match argument {
        ast.Unary(ast.Negate, _) => assert true, "negative pragma argument",
        else => assert false, "negative pragma"
      }
    },
    else => assert false, "pragma negative"
  }
}
