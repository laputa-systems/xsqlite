##! Native tests for DDL, DML, triggers and limits.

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

pure empty_table() -> ast.TableBody {
  ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false)
}

test statements_create_table_full {
  let parsed = one("CREATE TEMP TABLE IF NOT EXISTS main.t (a INTEGER PRIMARY KEY DESC ON CONFLICT REPLACE AUTOINCREMENT, b TEXT NOT NULL ON CONFLICT ABORT UNIQUE ON CONFLICT IGNORE DEFAULT 'x' COLLATE nocase CHECK (length(b) > 0), c REAL REFERENCES p(id) ON DELETE CASCADE ON UPDATE SET NULL DEFERRABLE INITIALLY DEFERRED, d INT GENERATED ALWAYS AS (a + 1) STORED, CONSTRAINT pk PRIMARY KEY (a, b COLLATE nocase DESC), UNIQUE (a, b), CHECK (a > 0), FOREIGN KEY (a) REFERENCES p(id) ON DELETE SET NULL) WITHOUT ROWID, STRICT")
  match parsed.statement {
    ast.MakeTable(table) => {
      assert table.temporary and table.if_not_exists, "create flags"
      assert table.name.schema != null and (table.name.schema ?? "") == "main", "table schema"
      assert table.name.name == "t", "table name"
      let body = match table.definition {
        ast.DefineColumns(tb) => tb,
        else => empty_table()
      }
      assert body.columns.len() == 4, "four columns"
      assert body.strict and body.without_rowid, "table options"
      let a = body.columns[0]
      assert a.name == "a" and a.primary_key and a.primary_key_descending, "primary key column"
      assert a.primary_key_conflict == ast.ConflictReplace and a.autoincrement, "pk conflict and autoincrement"
      assert (a.declared_type ?? "") == "INTEGER", "declared type"
      let b = body.columns[1]
      assert b.not_null and b.not_null_conflict == ast.ConflictAbort, "not null constraint"
      assert b.unique and b.unique_conflict == ast.ConflictIgnore, "unique constraint"
      assert b.default_value != null and (b.default_text ?? "") == "'x'", "default literal"
      assert (b.collation ?? "") == "nocase" and b.checks.len() == 1, "collation and check"
      let c = body.columns[2]
      assert c.references != null, "column references"
      let fk = c.references ?? ast.ForeignKey(columns: [], table: "", parent_columns: [], on_delete: ast.NoAction, on_update: ast.NoAction, deferred: false)
      assert fk.table == "p" and fk.parent_columns.len() == 1 and fk.parent_columns[0] == "id", "fk parent"
      assert fk.on_delete == ast.Cascade and fk.on_update == ast.SetNull and fk.deferred, "fk actions"
      assert fk.columns.len() == 1 and fk.columns[0] == "c", "fk local column"
      let d = body.columns[3]
      assert d.generated != null, "generated column"
      let gen = d.generated ?? ast.Generated(expr: ast.Literal(value.SqlNull), stored: false)
      assert gen.stored, "stored generated"
      assert body.keys.len() == 2, "two key constraints"
      assert body.keys[0].primary and body.keys[0].name != null and (body.keys[0].name ?? "") == "pk", "named primary key"
      assert body.keys[0].columns.len() == 2, "composite primary key"
      assert (body.keys[0].columns[1].collation ?? "") == "nocase" and body.keys[0].columns[1].descending, "indexed column collation and order"
      assert body.checks.len() == 1, "table check"
      assert body.foreign_keys.len() == 1, "table foreign key"
      assert body.foreign_keys[0].on_delete == ast.SetNull, "table fk action"
    },
    else => assert false, "create table"
  }
}

test statements_create_variants {
  match one("CREATE TABLE t AS SELECT 1").statement {
    ast.MakeTable(table) => match table.definition {
      ast.DefineSelect(_) => assert true, "create table as select",
      else => assert false, "create table as"
    },
    else => assert false, "create table as"
  }
  match one("CREATE UNIQUE INDEX IF NOT EXISTS main.i ON t (a COLLATE nocase DESC, b) WHERE a > 0").statement {
    ast.MakeIndex(index) => {
      assert index.unique and index.if_not_exists, "index flags"
      assert index.name.schema != null and (index.name.schema ?? "") == "main", "index schema"
      assert index.name.name == "i" and index.table == "t", "index names"
      assert index.columns.len() == 2, "index columns"
      assert (index.columns[0].collation ?? "") == "nocase" and index.columns[0].descending, "index column options"
      assert index.filter != null, "partial index predicate"
    },
    else => assert false, "create index"
  }
  match one("CREATE TEMP VIEW IF NOT EXISTS main.v (x, y) AS WITH c AS (SELECT 1, 2) SELECT * FROM c").statement {
    ast.MakeView(view) => {
      assert view.temporary and view.if_not_exists, "view flags"
      assert view.name.schema != null and (view.name.schema ?? "") == "main", "view schema"
      assert view.columns.len() == 2 and view.columns[0] == "x", "view columns"
      assert view.select.with_clause != null, "view select with clause"
    },
    else => assert false, "create view"
  }
  match one("CREATE VIRTUAL TABLE IF NOT EXISTS main.ft USING fts5(title, body, tokenize='porter')").statement {
    ast.MakeVirtual(virtual) => {
      assert virtual.if_not_exists, "virtual if not exists"
      assert virtual.name.name == "ft" and virtual.module_name == "fts5", "virtual names"
      assert virtual.args.len() == 3, "virtual args"
      assert virtual.args[0] == "title" and virtual.args[1] == "body" and virtual.args[2] == "tokenize='porter'", "virtual arg text"
    },
    else => assert false, "create virtual"
  }
  match one("CREATE TABLE t (a INT, b INT) STRICT, WITHOUT ROWID").statement {
    ast.MakeTable(table) => match table.definition {
      ast.DefineColumns(body) => assert body.strict and body.without_rowid, "both table options",
      else => assert false, "columns body"
    },
    else => assert false, "options order"
  }
}

test statements_drop_and_alter {
  match one("DROP TABLE IF EXISTS main.t").statement {
    ast.Drop(obj) => {
      assert obj.kind == ast.TableObject and obj.if_exists, "drop table"
      assert obj.name.schema != null and (obj.name.schema ?? "") == "main" and obj.name.name == "t", "drop name"
    },
    else => assert false, "drop"
  }
  match one("DROP INDEX i").statement {
    ast.Drop(obj) => assert obj.kind == ast.IndexObject and !obj.if_exists, "drop index",
    else => assert false, "drop index"
  }
  match one("DROP VIEW v").statement {
    ast.Drop(obj) => assert obj.kind == ast.ViewObject, "drop view",
    else => assert false, "drop view"
  }
  match one("DROP TRIGGER tr").statement {
    ast.Drop(obj) => assert obj.kind == ast.TriggerObject, "drop trigger",
    else => assert false, "drop trigger"
  }
  match one("ALTER TABLE main.t RENAME TO u").statement {
    ast.Alter(alter) => {
      assert alter.table.schema != null and (alter.table.schema ?? "") == "main", "alter table schema"
      match alter.action {
        ast.RenameTable(name) => assert name == "u", "rename table",
        else => assert false, "rename table action"
      }
    },
    else => assert false, "alter rename table"
  }
  match one("ALTER TABLE t RENAME COLUMN a TO b").statement {
    ast.Alter(alter) => match alter.action {
      ast.RenameColumn(rename) => assert rename.from == "a" and rename.to == "b", "rename column",
      else => assert false, "rename column action"
    },
    else => assert false, "alter rename column"
  }
  match one("ALTER TABLE t RENAME a TO b").statement {
    ast.Alter(alter) => match alter.action {
      ast.RenameColumn(rename) => assert rename.from == "a" and rename.to == "b", "rename column without COLUMN",
      else => assert false, "rename column implicit"
    },
    else => assert false, "alter rename implicit"
  }
  match one("ALTER TABLE t ADD COLUMN b INT DEFAULT 1").statement {
    ast.Alter(alter) => match alter.action {
      ast.AddColumn(col) => assert col.name == "b" and (col.default_text ?? "") == "1", "add column",
      else => assert false, "add column action"
    },
    else => assert false, "alter add"
  }
  match one("ALTER TABLE t DROP a").statement {
    ast.Alter(alter) => match alter.action {
      ast.DropColumn(name) => assert name == "a", "drop column",
      else => assert false, "drop column action"
    },
    else => assert false, "alter drop"
  }
  assert sql_error("CREATE TABLE t (a INT,)") == "near \")\": syntax error", "trailing comma"
  assert sql_error("CREATE TABLE t ()") == "near \")\": syntax error", "empty column list"
  assert sql_error("CREATE TABLE t (a INT) STRICT WITHOUT ROWID") == "near \"WITHOUT\": syntax error", "table options need comma"
  assert sql_error("ALTER TABLE t FOO") == "near \"FOO\": syntax error", "unknown alter action"
}

test statements_insert_shapes {
  match one("WITH c AS (SELECT 1) INSERT OR REPLACE INTO main.t AS x (a, b) VALUES (1, 2), (3, 4) ON CONFLICT (a) WHERE a > 0 DO UPDATE SET b = 5 WHERE b < 10 RETURNING *, a").statement {
    ast.InsertRows(insert) => {
      assert insert.with_clause != null, "insert with clause"
      assert insert.conflict == ast.ConflictReplace, "insert conflict"
      assert insert.table.schema != null and (insert.table.schema ?? "") == "main", "insert schema"
      assert insert.table.name == "t", "insert table"
      assert insert.alias != null and (insert.alias ?? "") == "x", "insert alias"
      assert insert.columns.len() == 2, "insert columns"
      match insert.source {
        ast.InsertSelect(query) => match query.body {
          ast.Values(rows) => assert rows.len() == 2 and rows[0].len() == 2, "values as select",
          else => assert false, "values body"
        },
        else => assert false, "insert select source"
      }
      assert insert.upserts.len() == 1, "one upsert"
      let upsert = insert.upserts[0]
      assert upsert.target.len() == 1 and upsert.target_filter != null, "upsert target and filter"
      assert upsert.assignments != null, "upsert assignments"
      assert upsert.filter != null, "upsert update filter"
      assert insert.returning.len() == 2, "returning columns"
      match insert.returning[0] {
        ast.AllColumns => assert true, "returning star",
        else => assert false, "returning star"
      }
    },
    else => assert false, "insert rows"
  }
  match one("INSERT INTO t DEFAULT VALUES").statement {
    ast.InsertRows(insert) => match insert.source {
      ast.InsertDefaults => assert true, "default values",
      else => assert false, "default values source"
    },
    else => assert false, "insert defaults"
  }
  match one("INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING").statement {
    ast.InsertRows(insert) => {
      assert insert.upserts.len() == 1, "do nothing upsert"
      assert insert.upserts[0].assignments == null, "do nothing assignments null"
    },
    else => assert false, "insert do nothing"
  }
  match one("REPLACE INTO t VALUES (1)").statement {
    ast.InsertRows(insert) => assert insert.conflict == ast.ConflictReplace, "replace shorthand",
    else => assert false, "replace"
  }
  assert sql_error("INSERT INTO t AS x VALUES (1)") == "ok", "alias requires AS but accepts"
  assert sql_error("INSERT INTO t x VALUES (1)") == "near \"x\": syntax error", "bare insert alias rejected"
  assert sql_error("INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING ON CONFLICT DO UPDATE SET a = 2") == "near \"ON\": syntax error", "second upsert rejected"
}

test statements_update_delete_shapes {
  match one("WITH c AS (SELECT 1) UPDATE OR IGNORE main.t AS x INDEXED BY i SET a = 1, (b, c) = (2, 3) FROM u JOIN v ON u.id = v.id WHERE x.a = 1 RETURNING a").statement {
    ast.UpdateRows(update) => {
      assert update.with_clause != null and update.conflict == ast.ConflictIgnore, "update with and conflict"
      assert update.target.table.name == "t" and update.target.alias != null and (update.target.alias ?? "") == "x", "update target"
      match update.target.hint {
        ast.IndexedBy(name) => assert name == "i", "update index hint",
        else => assert false, "update hint"
      }
      assert update.assignments.len() == 2, "update assignments"
      assert update.source != null and update.filter != null, "update source and where"
      assert update.returning.len() == 1, "update returning"
      assert update.order_by.len() == 0 and update.limit == null and update.offset == null, "update order and limit fields left empty"
    },
    else => assert false, "update rows"
  }
  match one("DELETE FROM t AS x NOT INDEXED WHERE a = 1 RETURNING a").statement {
    ast.DeleteRows(deletion) => {
      assert deletion.target.table.name == "t" and deletion.target.alias != null and (deletion.target.alias ?? "") == "x", "delete target"
      match deletion.target.hint {
        ast.NotIndexed => assert true, "delete not indexed",
        else => assert false, "delete hint"
      }
      assert deletion.filter != null and deletion.returning.len() == 1, "delete filter and returning"
      assert deletion.order_by.len() == 0 and deletion.limit == null and deletion.offset == null, "delete order and limit fields left empty"
    },
    else => assert false, "delete rows"
  }
  assert sql_error("UPDATE t SET a = 1 ORDER BY a LIMIT 1") == "near \"ORDER\": syntax error", "update order rejected"
  assert sql_error("UPDATE t SET a = 1 LIMIT 1") == "near \"LIMIT\": syntax error", "update limit rejected"
  assert sql_error("DELETE FROM t ORDER BY a") == "near \"ORDER\": syntax error", "delete order rejected"
  assert sql_error("DELETE FROM t LIMIT 1") == "near \"LIMIT\": syntax error", "delete limit rejected"
  assert sql_error("UPDATE t x SET a = 1") == "near \"x\": syntax error", "update bare alias rejected"
  assert sql_error("DELETE FROM t x") == "near \"x\": syntax error", "delete bare alias rejected"
}

test statements_triggers {
  let parsed = one("CREATE TEMP TRIGGER IF NOT EXISTS main.tr AFTER UPDATE OF a, b ON main.t FOR EACH ROW WHEN new.a > 0 BEGIN UPDATE t SET a = 1; INSERT INTO t VALUES (1); DELETE FROM t WHERE a = 2; SELECT 1; END")
  match parsed.statement {
    ast.MakeTrigger(trigger) => {
      assert trigger.temporary and trigger.if_not_exists, "trigger flags"
      assert trigger.name.schema != null and (trigger.name.schema ?? "") == "main" and trigger.name.name == "tr", "trigger name"
      assert trigger.time == ast.After, "trigger time"
      match trigger.event {
        ast.OnUpdate(columns) => assert columns.len() == 2 and columns[0] == "a", "trigger update columns",
        else => assert false, "trigger event"
      }
      assert trigger.table.name == "t", "trigger table"
      assert trigger.condition != null, "trigger when"
      assert trigger.body.len() == 4, "trigger body statements"
    },
    else => assert false, "create trigger"
  }
  match one("CREATE TRIGGER tr BEFORE DELETE ON t BEGIN SELECT 1; END").statement {
    ast.MakeTrigger(trigger) => {
      assert trigger.time == ast.Before, "trigger default and before"
      match trigger.event {
        ast.OnDelete => assert trigger.body.len() == 1, "delete event",
        else => assert false, "delete event"
      }
    },
    else => assert false, "create trigger delete"
  }
  match one("CREATE TRIGGER tr INSTEAD OF INSERT ON v BEGIN SELECT 1; END").statement {
    ast.MakeTrigger(trigger) => {
      assert trigger.time == ast.InsteadOf, "instead of"
      match trigger.event {
        ast.OnInsert => assert true, "insert event",
        else => assert false, "insert event"
      }
    },
    else => assert false, "instead of trigger"
  }
  assert sql_error("CREATE TRIGGER tr INSERT ON t BEGIN SELECT 1 END") == "incomplete input", "trigger step needs semicolon"
  assert sql_error("CREATE TRIGGER tr ON t BEGIN SELECT 1; END") == "near \"ON\": syntax error", "trigger needs event"
}

test statements_limits {
  let small = transaction.Limits(value_bytes: 10, sql_bytes: 1000, expression_depth: 2, compound_terms: 2, columns: 2, parameters: 2, trigger_depth: 1, dirty_pages: 1, sort_rows: 1)
  match parser.parse_next("SELECT 1, 2, 3", small) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "columns", "select column limit",
    else => assert false, "select column limit"
  }
  match parser.parse_next("SELECT 1 UNION SELECT 2 UNION SELECT 3", small) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "compound_terms", "compound limit",
    else => assert false, "compound limit"
  }
  match parser.parse_next("SELECT ?1, ?4", small) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "parameters", "parameter limit",
    else => assert false, "parameter limit"
  }
  match parser.parse_next("SELECT ((((1))))", small) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "expression_depth", "statement depth limit",
    else => assert false, "statement depth limit"
  }
  match parser.parse_next("SELECT 'abcdefghijkl'", small) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "value_bytes", "statement value limit",
    else => assert false, "statement value limit"
  }
  let large_stmt = transaction.Limits(value_bytes: 10, sql_bytes: 5, expression_depth: 2, compound_terms: 2, columns: 2, parameters: 2, trigger_depth: 1, dirty_pages: 1, sort_rows: 1)
  match parser.parse_next("SELECT 1", large_stmt) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => assert limit == "sql_bytes", "sql length limit",
    else => assert false, "sql length limit"
  }
}
