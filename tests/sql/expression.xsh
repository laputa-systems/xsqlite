##! Native tests for SQLite expression parsing.

use src.contracts.ast
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.expression

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 100000, sql_bytes: 100000, expression_depth: 100, compound_terms: 100, columns: 100, parameters: 100, trigger_depth: 10, dirty_pages: 100, sort_rows: 100)
}

pure parse_ok(sql: Str) -> ast.Expr {
  match expression.parse_expression(sql, lim()) {
    Ok(expr) => expr,
    Err(_) => ast.Column(ast.ColumnRef(schema: null, table: null, name: "__parse_failed__", double_quoted: false))
  }
}

pure sql_error(sql: Str) -> Str {
  match expression.parse_expression(sql, lim()) {
    Ok(_) => "ok",
    Err(failure.DbError.Sql {message}) => message,
    Err(failure.DbError.Unsupported {feature, ..}) => f"unsupported:{feature}",
    Err(_) => "other"
  }
}

test expression_literals {
  match parse_ok("NULL") {
    ast.Literal(value.SqlNull) => assert true, "null literal",
    else => assert false, "null"
  }
  match parse_ok("TRUE") {
    ast.Literal(value.SqlInt(v)) => assert v == 1, "true literal",
    else => assert false, "true"
  }
  match parse_ok("FALSE") {
    ast.Literal(value.SqlInt(v)) => assert v == 0, "false literal",
    else => assert false, "false"
  }
  match parse_ok("'a''b'") {
    ast.Literal(value.SqlText(text)) => assert (text.utf8() ?? "") == "a'b", "string literal",
    else => assert false, "string"
  }
  match parse_ok("x'00FF'") {
    ast.Literal(value.SqlBlob(blob)) => assert blob.len() == 2, "blob literal",
    else => assert false, "blob"
  }
  match parse_ok("0xFFFFFFFFFFFFFFFF") {
    ast.Literal(value.SqlInt(v)) => assert v == -1, "hex wrap",
    else => assert false, "hex"
  }
  match parse_ok("9223372036854775808") {
    ast.Literal(value.SqlReal(f)) => assert f > 9.0e18, "overflow to real",
    else => assert false, "overflow"
  }
  match parse_ok("-9223372036854775808") {
    ast.Literal(value.SqlInt(v)) => assert v == -9223372036854775807 - 1, "integer minimum",
    else => assert false, "min int"
  }
  match parse_ok("1_000") {
    ast.Literal(value.SqlInt(v)) => assert v == 1000, "digit separator",
    else => assert false, "separator"
  }
  match parse_ok("CURRENT_TIMESTAMP") {
    ast.Function(call) => assert call.name == "CURRENT_TIMESTAMP" and call.args.len() == 0, "current timestamp",
    else => assert false, "current timestamp"
  }
}

test expression_names_and_parameters {
  match parse_ok("a") {
    ast.Column(reference) => assert reference.name == "a" and !reference.double_quoted, "bare column",
    else => assert false, "column"
  }
  match parse_ok("\"a\"\"b\"") {
    ast.Column(reference) => assert reference.name == "a\"b" and reference.double_quoted, "double quoted column",
    else => assert false, "double quoted"
  }
  match parse_ok("[c]") {
    ast.Column(reference) => assert reference.name == "c" and !reference.double_quoted, "bracket column",
    else => assert false, "bracket"
  }
  match parse_ok("`d``e`") {
    ast.Column(reference) => assert reference.name == "d`e", "backtick column",
    else => assert false, "backtick"
  }
  match parse_ok("tbl.col") {
    ast.Column(reference) => assert reference.table != null and (reference.table ?? "") == "tbl" and reference.name == "col", "qualified column",
    else => assert false, "qualified"
  }
  match parse_ok("main.t.c") {
    ast.Column(reference) => {
      assert reference.schema != null and (reference.schema ?? "") == "main", "schema"
      assert reference.table != null and (reference.table ?? "") == "t", "table"
      assert reference.name == "c", "name"
    },
    else => assert false, "three-part"
  }
  match parse_ok("? + :a + ?3 + @b + $c") {
    ast.Binary(ast.Add, left, ast.Parameter(fifth)) => {
      assert fifth == 5, "last parameter index"
      match left {
        ast.Binary(ast.Add, left2, ast.Parameter(fourth)) => {
          assert fourth == 4, "fourth parameter index"
          match left2 {
            ast.Binary(ast.Add, ast.Binary(ast.Add, ast.Parameter(first), ast.Parameter(second)), ast.Parameter(third)) => {
              assert first == 1 and second == 2 and third == 3, "first three parameter indexes"
            },
            else => assert false, "third add"
          }
        },
        else => assert false, "second add"
      }
    },
    else => assert false, "first add"
  }
}

test expression_precedence {
  match parse_ok("1 + 2 * 3") {
    ast.Binary(ast.Add, _, right) => match right {
      ast.Binary(ast.Multiply, _, _) => assert true, "multiplication binds tighter",
      else => assert false, "multiply"
    },
    else => assert false, "add"
  }
  match parse_ok("-a * b") {
    ast.Binary(ast.Multiply, ast.Unary(ast.Negate, _), _) => assert true, "unary minus binds tighter than multiply",
    else => assert false, "unary multiply"
  }
  match parse_ok("a COLLATE nocase || b") {
    ast.Binary(ast.Concat, ast.Collate(_, name), _) => assert name == "nocase", "collate binds tighter than concat",
    else => assert false, "collate concat"
  }
  match parse_ok("a || b COLLATE nocase") {
    ast.Binary(ast.Concat, _, ast.Collate(_, name)) => assert name == "nocase", "collate on right operand",
    else => assert false, "right collate"
  }
  match parse_ok("NOT a = b") {
    ast.Unary(ast.LogicalNot, ast.Binary(ast.Equal, _, _)) => assert true, "not binds looser than comparison",
    else => assert false, "not equal"
  }
  match parse_ok("a = b AND c = d OR e") {
    ast.Binary(ast.LogicalOr, ast.Binary(ast.LogicalAnd, _, _), _) => assert true, "and binds tighter than or",
    else => assert false, "and or"
  }
  match parse_ok("a LIKE b ESCAPE 'x'") {
    ast.Pattern(test) => {
      assert test.op == ast.Like and !test.negated, "like"
      assert test.escape != null, "escape"
    },
    else => assert false, "like escape"
  }
  match parse_ok("a NOT LIKE b") {
    ast.Pattern(test) => assert test.op == ast.Like and test.negated, "not like",
    else => assert false, "not like"
  }
  match parse_ok("a IS DISTINCT FROM b") {
    ast.Binary(ast.IsNot, _, _) => assert true, "is distinct from",
    else => assert false, "is distinct"
  }
  match parse_ok("a IS NOT DISTINCT FROM b") {
    ast.Binary(ast.Is, _, _) => assert true, "is not distinct from",
    else => assert false, "is not distinct"
  }
  match parse_ok("a NOT NULL") {
    ast.Unary(ast.NotNullTest, _) => assert true, "not null postfix",
    else => assert false, "not null"
  }
  match parse_ok("a ISNULL") {
    ast.Unary(ast.IsNullTest, _) => assert true, "isnull postfix",
    else => assert false, "isnull"
  }
  match parse_ok("a BETWEEN 1 AND 2 + 3") {
    ast.Between(range) => match range.high {
      ast.Binary(ast.Add, _, _) => assert !range.negated, "between high arithmetic",
      else => assert false, "between high"
    },
    else => assert false, "between"
  }
  match parse_ok("a NOT BETWEEN 1 AND 2") {
    ast.Between(range) => assert range.negated, "not between",
    else => assert false, "not between"
  }
  match parse_ok("a ->> 'x' ->> 'y'") {
    ast.Binary(ast.JsonExtractText, _, _) => assert true, "arrow left associative",
    else => assert false, "json text"
  }
}

test expression_function_case_cast {
  match parse_ok("count(DISTINCT a)") {
    ast.Function(call) => {
      assert call.name == "count" and call.distinct and call.args.len() == 1, "distinct function"
    },
    else => assert false, "function"
  }
  match parse_ok("count(*)") {
    ast.Function(call) => assert call.star and call.args.len() == 0, "star function",
    else => assert false, "star"
  }
  match parse_ok("CASE a WHEN 1 THEN 'x' ELSE 'y' END") {
    ast.Case(node) => {
      assert node.subject != null and node.arms.len() == 1 and node.otherwise != null, "case"
    },
    else => assert false, "case"
  }
  match parse_ok("CAST(a AS VARCHAR(10))") {
    ast.Cast(_, type_name) => assert type_name == "VARCHAR(10)", "cast type text",
    else => assert false, "cast"
  }
  match parse_ok("EXISTS (SELECT 1)") {
    ast.Exists(_) => assert true, "exists subquery",
    else => assert false, "exists"
  }
  match parse_ok("(SELECT 1)") {
    ast.Scalar(_) => assert true, "scalar subquery",
    else => assert false, "scalar"
  }
  match parse_ok("(1, 2)") {
    ast.RowValue(items) => assert items.len() == 2, "row value",
    else => assert false, "row value"
  }
  match parse_ok("a IN (1, 2)") {
    ast.In(test) => match test.source {
      ast.InList(items) => assert items.len() == 2 and !test.negated, "in list",
      else => assert false, "in list source"
    },
    else => assert false, "in"
  }
  match parse_ok("a IN (SELECT 1)") {
    ast.In(test) => match test.source {
      ast.InSelect(_) => assert true, "in select",
      else => assert false, "in select source"
    },
    else => assert false, "in select"
  }
  match parse_ok("a IN main.t") {
    ast.In(test) => match test.source {
      ast.InTable(t) => assert t.schema != null and (t.schema ?? "") == "main" and t.name == "t", "in table",
      else => assert false, "in table source"
    },
    else => assert false, "in table"
  }
}

test expression_errors {
  assert sql_error("SELECT") == "near \"SELECT\": syntax error", "reserved word in expression"
  assert sql_error("1 +") == "incomplete input", "incomplete binary operand"
  assert sql_error("'abc") == "unrecognized token: \"'abc\"", "unterminated string"
  assert sql_error("1 2") == "near \"2\": syntax error", "trailing token"
  assert sql_error("") == "incomplete input", "empty expression"
  assert sql_error("1__2") == "unrecognized token: \"1__2\"", "bad numeric separator"
  assert sql_error("0x10000000000000000") == "hex literal too big: 0x10000000000000000", "hex too big"
  assert sql_error("?0") == "variable number must be between ?1 and ?32766", "zero parameter index"
}

test expression_limits {
  let tiny = transaction.Limits(value_bytes: 3, sql_bytes: 4, expression_depth: 2, compound_terms: 1, columns: 1, parameters: 1, trigger_depth: 1, dirty_pages: 1, sort_rows: 1)
  match expression.parse_expression("'abcd'", tiny) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "sql_bytes", "sql byte limit first",
    else => assert false, "sql byte limit"
  }
  let small = transaction.Limits(value_bytes: 3, sql_bytes: 1000, expression_depth: 2, compound_terms: 1, columns: 1, parameters: 1, trigger_depth: 1, dirty_pages: 1, sort_rows: 1)
  match expression.parse_expression("'abcd'", small) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "value_bytes", "value byte limit",
    else => assert false, "value byte limit"
  }
  match expression.parse_expression("((((1))))", small) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "expression_depth", "depth limit",
    else => assert false, "depth limit"
  }
  match expression.parse_expression("? + ?", small) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "parameters", "parameter limit",
    else => assert false, "parameter limit"
  }
}
