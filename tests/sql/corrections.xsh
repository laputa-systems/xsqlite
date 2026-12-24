##! Native tests for SQLite 3.54 grammar corrections.

use src.contracts.ast
use src.contracts.failure
use src.contracts.transaction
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

pure outcome(sql: Str) -> Str {
  match parser.parse_next(sql, lim()) {
    Ok(_) => "accept",
    Err(failure.DbError.Sql {message}) => "syntax:" + message,
    Err(failure.DbError.Unsupported {feature, ..}) => "unsupported:" + feature,
    Err(_) => "other"
  }
}

test corrections_accepts {
  match one("ALTER TABLE t ADD COLUMN a INT NOT NULL DEFAULT 0;").statement {
    ast.Alter(alter) => match alter.action {
      ast.AddColumn(col) => assert col.not_null and (col.default_text ?? "") == "0", "add column with semicolon",
      else => assert false, "add column action"
    },
    else => assert false, "add column"
  }
  assert outcome("ALTER TABLE t ADD a;") == "accept", "add column shorthand with semicolon"
  match one("BEGIN TRANSACTION foo").statement {
    ast.Begin(ast.BeginDeferred) => assert true, "begin transaction name",
    else => assert false, "begin named"
  }
  match one("BEGIN TRANSACTION IMMEDIATE").statement {
    ast.Begin(ast.BeginImmediate) => assert true, "begin transaction immediate",
    else => assert false, "begin transaction immediate"
  }
  match one("BEGIN IMMEDIATE TRANSACTION foo").statement {
    ast.Begin(ast.BeginImmediate) => assert true, "begin immediate transaction name",
    else => assert false, "begin immediate named"
  }
  match one("COMMIT TRANSACTION foo").statement {
    ast.Commit => assert true, "commit transaction name",
    else => assert false, "commit named"
  }
  match one("END TRANSACTION foo").statement {
    ast.Commit => assert true, "end transaction name",
    else => assert false, "end named"
  }
  match one("ROLLBACK TRANSACTION foo").statement {
    ast.RollbackAll => assert true, "rollback transaction name",
    else => assert false, "rollback named"
  }
  match one("ROLLBACK TRANSACTION foo TO SAVEPOINT bar").statement {
    ast.RollbackTo(name) => assert name == "bar", "rollback named to savepoint",
    else => assert false, "rollback to named"
  }
  match one("CREATE TABLE a(b, c, UNIQUE(b) CHECK(c > 0))").statement {
    ast.MakeTable(table) => match table.definition {
      ast.DefineColumns(body) => assert body.columns.len() == 2 and body.keys.len() == 1 and body.checks.len() == 1, "adjacent table constraints",
      else => assert false, "columns body"
    },
    else => assert false, "create table"
  }
  match one("SELECT * FROM t1 LEFT NATURAL JOIN t2").statement {
    ast.Query(query) => match query.body {
      ast.Core(core) => {
        let source = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
        match source {
          ast.FromJoin(join) => assert join.kind == ast.LeftJoin and join.natural, "left natural join",
          else => assert false, "left natural source"
        }
      },
      else => assert false, "join core"
    },
    else => assert false, "join query"
  }
  match one("SELECT * FROM a, b ON 1").statement {
    ast.Query(query) => match query.body {
      ast.Core(core) => {
        let source = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
        match source {
          ast.FromJoin(join) => assert join.kind == ast.CrossJoin and join.on != null, "comma join with on",
          else => assert false, "comma on source"
        }
      },
      else => assert false, "comma on core"
    },
    else => assert false, "comma on query"
  }
}

test corrections_unsupported {
  assert outcome("SELECT x IN t(1)") == "unsupported:table-valued function in IN", "table-valued function in IN"
  assert outcome("ALTER TABLE t ALTER COLUMN a DROP NOT NULL") == "unsupported:ALTER COLUMN DROP NOT NULL", "alter column drop not null"
  assert outcome("ALTER TABLE t DROP CONSTRAINT x") == "unsupported:DROP CONSTRAINT", "drop constraint"
  assert outcome("ALTER TABLE t ADD CONSTRAINT c CHECK (1)") == "unsupported:ADD CONSTRAINT", "add constraint"
}

test corrections_rejects {
  assert outcome("COMMIT END") == "syntax:near \"END\": syntax error", "commit end"
  assert outcome("BEGIN TRANSACTION IMMEDIATE foo") == "syntax:near \"foo\": syntax error", "begin transaction immediate name"
  assert outcome("EXPLAIN EXPLAIN SELECT 1") == "syntax:near \"EXPLAIN\": syntax error", "nested explain"
  assert outcome("EXPLAIN SELECT 1 )") == "syntax:near \")\": syntax error", "explain trailing token"
  assert outcome("SELECT x IN t()1") == "syntax:near \"1\": syntax error", "table-valued IN trailing token"
  assert outcome("SELECT * FROM a LEFT INNER JOIN b") == "syntax:unknown join type: LEFT INNER", "left inner join"
  assert outcome("SELECT * FROM a CROSS LEFT JOIN b") == "syntax:unknown join type: CROSS LEFT", "cross left join"
  assert outcome("SELECT * FROM a OUTER JOIN b") == "syntax:unknown join type: OUTER", "outer join"
  assert outcome("UPDATE t SET a = 1 ORDER BY a") == "syntax:near \"ORDER\": syntax error", "update order"
  assert outcome("DELETE FROM t LIMIT 1") == "syntax:near \"LIMIT\": syntax error", "delete limit"
  assert outcome("UPDATE t x SET a = 1") == "syntax:near \"x\": syntax error", "update bare alias"
  assert outcome("DELETE FROM t x") == "syntax:near \"x\": syntax error", "delete bare alias"
  assert outcome("INSERT INTO t x VALUES (1)") == "syntax:near \"x\": syntax error", "insert bare alias"
  assert outcome("SELECT CAST(1 AS INT(1, 2, 3))") == "syntax:near \",\": syntax error", "cast max two args"
  assert outcome("SELECT count(DISTINCT *)") == "syntax:near \"*\": syntax error", "distinct star"
  assert outcome("PRAGMA synchronous = WHERE") == "syntax:near \"WHERE\": syntax error", "pragma reserved word"
  assert outcome("PRAGMA synchronous = ON") == "accept", "pragma on"
  assert outcome("PRAGMA synchronous = DELETE") == "accept", "pragma delete"
  assert outcome("PRAGMA synchronous = DEFAULT") == "accept", "pragma default"
  assert outcome("CREATE TABLE c(path LEFT TEXT)") == "syntax:near \"LEFT\": syntax error", "join keyword not type"
  assert outcome("CREATE TABLE c(d TEXT DEFAULT datetime('now'))") == "syntax:near \"(\": syntax error", "default function needs parens"
  assert outcome("CREATE TABLE c(d TEXT DEFAULT datetime(('now')))") == "syntax:near \"(\": syntax error", "default nested function needs parens"
  assert outcome("CREATE TABLE c(d TEXT DEFAULT (datetime('now')))") == "accept", "default parenthesized function"
  assert outcome("CREATE TABLE c(d TEXT DEFAULT CURRENT_TIMESTAMP)") == "accept", "default current timestamp"
}
