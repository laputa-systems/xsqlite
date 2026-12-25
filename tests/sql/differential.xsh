##! Reference-only differential check of accept versus syntax error.

use src.contracts.ast
use src.contracts.failure
use src.contracts.transaction
use src.sql.parser
use src.sql.token
use sqlite

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 100, compound_terms: 100, columns: 100, parameters: 100, trigger_depth: 10, dirty_pages: 100, sort_rows: 100)
}

pure our_verdict(sql: Str) -> Str {
  match parser.parse_next(sql, lim()) {
    Ok(_) => "accept",
    Err(failure.DbError.Unsupported {feature, ..}) => "unsupported:" + feature,
    Err(failure.DbError.Sql {..}) => "syntax",
    Err(_) => "other"
  }
}

pure verdict_base(ours: Str) -> Str {
  if ours.starts_with("unsupported:") { "unsupported" } else { ours }
}

pure verdict_agrees(ours: Str, reference: Str) -> Bool {
  let base = verdict_base(ours)
  if base == "unsupported" {
    reference == "accept"
  } else {
    base == reference
  }
}

pure unsupported_feature(out: Str) -> Str {
  out.byte_slice(offset: 12)
}

proc reference_verdict_with(db, sql: Str) -> Str {
  match db.query(sql) {
    Ok(_) => "accept",
    Err(e) => {
      if is_syntax_message(e.message) {
        "syntax"
      } else if e.message.find("query requires a statement with result columns") != null {
        match db.execute(sql) {
          Ok(_) => "accept",
          Err(e2) => if is_syntax_message(e2.message) { "syntax" } else { "accept" }
        }
      } else {
        "accept"
      }
    }
  }
}

proc reference_mutation_verdict_with(db, sql: Str) -> Str {
  let prefixed = "EXPLAIN " + sql
  match db.query(prefixed) {
    Ok(_) => "accept",
    Err(e) => {
      if is_syntax_message(e.message) {
        "syntax"
      } else if e.message.find("query requires a statement with result columns") != null {
        match db.execute(prefixed) {
          Ok(_) => "accept",
          Err(e2) => if is_syntax_message(e2.message) { "syntax" } else { "undecided" }
        }
      } else {
        "undecided"
      }
    }
  }
}

pure is_syntax_message(message: Str) -> Bool {
  message.find("syntax error") != null or message.find("unrecognized token") != null or message.find("incomplete input") != null or message.find("hex literal too big") != null or message.find("variable number must be between") != null or message.find("unknown table option:") != null or message.find("a JOIN clause is required before ON") != null or message.find("error in generated column") != null or message.find("unknown join type") != null
}

proc reference_verdict(sql: Str) -> Str {
  let db = sqlite.memory()?
  let lower = sql.lower()
  if lower.starts_with("create trigger") or lower.starts_with("create temp trigger") or lower.starts_with("create temporary trigger") {
    let _ = db.execute("CREATE TABLE t(a, b)")?
    let _ = db.execute("CREATE TABLE u(a, b)")?
    let _ = db.execute("CREATE TABLE p(id INTEGER PRIMARY KEY)")?
    let _ = db.execute("CREATE VIEW v AS SELECT 1")?
  }
  reference_verdict_with(db, sql)
}

pure empty_parsed() -> ast.Parsed {
  ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
}

pure our_tail_check(sql: Str) -> Bool {
  match parser.parse_next(sql, lim()) {
    Ok(maybe) => {
      let parsed = maybe ?? empty_parsed()
      if maybe == null or parsed.tail.trim() != "SELECT 1" {
        false
      } else {
        match parser.parse_next(parsed.tail, lim()) {
          Ok(rest) => {
            let second = rest ?? empty_parsed()
            rest != null and second.tail == "" and second.text.trim() == "SELECT 1"
          },
          Err(_) => false
        }
      }
    },
    Err(_) => false
  }
}

type RandStep = {state: Int, value: Int}

pure next_rand(state: Int) -> RandStep {
  let next_state = (state * 1103515245 + 12345) % 2147483647
  let safe = if next_state <= 0 { 1 } else { next_state }
  RandStep(state: safe, value: safe)
}

pure cut_text(text: Str, from: Int, to: Int) -> Str {
  text.byte_slice(offset: from, length: to - from)
}

const MUTATION_KEYWORDS: List[Str] = [
  "SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "FULL", "INNER", "CROSS", "OUTER",
  "NATURAL", "ON", "USING", "GROUP", "BY", "ORDER", "LIMIT", "UNION", "ALL", "VALUES",
  "INTO", "SET", "TABLE", "INDEX", "VIEW", "TRIGGER", "PRAGMA", "BEGIN", "COMMIT",
  "ROLLBACK", "DEFAULT", "NULL", "NOT", "AND", "OR", "IS", "IN", "LIKE", "BETWEEN",
  "CASE", "WHEN", "THEN", "ELSE", "END", "CAST", "AS", "HAVING", "DISTINCT", "ASC",
  "DESC", "RETURNING", "CONFLICT", "DO", "UPDATE", "DELETE", "INSERT", "CREATE", "ALTER",
  "DROP", "STRICT", "WITHOUT", "ROWID", "GENERATED", "ALWAYS", "STORED", "VIRTUAL",
  "CHECK", "UNIQUE", "PRIMARY", "KEY", "REFERENCES", "COLLATE", "AUTOINCREMENT",
  "SAVEPOINT", "RELEASE", "TRANSACTION", "EXCLUSIVE", "IMMEDIATE", "DEFERRED", "EXPLAIN",
  "ADD", "COLUMN", "RENAME", "TO", "OF", "EXISTS", "IF", "TEMP", "TEMPORARY", "WITH",
  "RECURSIVE", "WINDOW", "OVER", "PARTITION", "ROWS", "RANGE", "GROUPS", "PRECEDING",
  "FOLLOWING", "CURRENT", "ROW", "EXCLUDE", "TIES", "OTHERS", "UNBOUNDED", "FILTER",
  "MATERIALIZED", "ATTACH", "DETACH", "VACUUM", "ANALYZE", "REINDEX", "CONSTRAINT",
  "FOREIGN", "MATCH", "DEFERRABLE", "INITIALLY", "CASCADE", "RESTRICT", "ACTION"
]

const MUTATION_SCHEMA: List[Str] = [
  "CREATE TABLE t(a, b, c, d, e, x, id, y, z)",
  "CREATE TABLE u(a, b, c, d, e, x, id, y, z)",
  "CREATE TABLE p(id INTEGER PRIMARY KEY, a, b, x)",
  "CREATE TABLE a(x, id, y)",
  "CREATE TABLE b(x, y)",
  "CREATE TABLE c(x, y, path, d)",
  "CREATE TABLE d(x, y)",
  "CREATE TABLE t1(x, y)",
  "CREATE TABLE t2(x, y)",
  "CREATE VIEW v AS SELECT 1 AS a, 2 AS b"
]

pure mutate_sql(base: Str, toks: List[token.Tok], op: Int, ti: Int, keyword_index: Int) -> Str {
  let n = toks.len() - 1
  let tok = toks[ti]
  let len = base.byte_len()
  let head = cut_text(base, 0, tok.start)
  let tail = cut_text(base, tok.end, len)
  if op == 0 {
    head + tail
  } else if op == 1 {
    cut_text(base, 0, tok.end) + " " + tok.text + cut_text(base, tok.end, len)
  } else if op == 2 {
    if ti + 1 < n {
      let next_tok = toks[ti + 1]
      cut_text(base, 0, tok.start) + next_tok.text + cut_text(base, tok.end, next_tok.start) + tok.text + cut_text(base, next_tok.end, len)
    } else if ti > 0 {
      let prev_tok = toks[ti - 1]
      cut_text(base, 0, prev_tok.start) + tok.text + cut_text(base, prev_tok.end, tok.start) + prev_tok.text + cut_text(base, tok.end, len)
    } else {
      base
    }
  } else if op == 3 {
    head + MUTATION_KEYWORDS[keyword_index % MUTATION_KEYWORDS.len()] + tail
  } else if ti == 0 {
    cut_text(base, 0, tok.end)
  } else {
    cut_text(base, 0, tok.start)
  }
}

const VALID_ONE: List[Str] = [
  "SELECT 1",
  "SELECT NULL, TRUE, FALSE",
  "SELECT 0xFFFFFFFFFFFFFFFF, 0x8000000000000000, 0x7FFFFFFFFFFFFFFF",
  "SELECT 9223372036854775808, -9223372036854775808, 9999999999999999999999999999999999999999",
  "SELECT 1_000, 1_2_3, 1_000.000_1, 0.0_1e1_0, 0x1_2_3",
  "SELECT 1., .5, 1.5e2, 1.e2, 1E2, 1e+2, 1e-2",
  "SELECT 'a''b', '', 'line\nbreak'",
  "SELECT x'', x'00', X'0aF0'",
  "SELECT \"a\"\"b\", [a], `a``b`, 'a''b'",
  "SELECT ?, ?12, :a, @b, $c, $c::d, $e(x), $f::g(x)",
  "SELECT ? + ? + :a + :a + @b + $c",
  "SELECT -1, +1, ~1, NOT 1",
  "SELECT 1 + 2 * 3 - 4 / 2 % 3",
  "SELECT 1 || 2, 1 -> 'a', 1 ->> 'a', 1 & 2, 1 | 2, 1 << 2, 1 >> 2",
  "SELECT -a * b, +a / b, ~a & b, -a COLLATE nocase",
  "SELECT a COLLATE nocase || b, a || b COLLATE nocase",
  "SELECT a = b, a == b, a != b, a <> b, a < b, a <= b, a > b, a >= b",
  "SELECT a IS NULL, a IS NOT NULL, a ISNULL, a NOTNULL, a NOT NULL",
  "SELECT a IS b, a IS NOT b, a IS DISTINCT FROM b, a IS NOT DISTINCT FROM b",
  "SELECT a LIKE b, a NOT LIKE b, a LIKE b ESCAPE 'x'",
  "SELECT a GLOB b, a NOT GLOB b, a REGEXP b, a MATCH b",
  "SELECT a BETWEEN 1 AND 2, a NOT BETWEEN 1 + 1 AND 2 * 3",
  "SELECT a IN (), a IN (1, 2), a NOT IN (1, 2), a IN (SELECT 1), a IN main.t",
  "SELECT NOT a = b, NOT a IN (1), NOT a BETWEEN 1 AND 2",
  "SELECT a = b AND c = d OR e = f",
  "SELECT CASE WHEN a THEN 1 WHEN b THEN 2 ELSE 3 END",
  "SELECT CASE a WHEN 1 THEN 'x' WHEN 2 THEN 'y' ELSE 'z' END",
  "SELECT count(*), count(DISTINCT a), sum(a) FILTER (WHERE a > 0)",
  "SELECT group_concat(a, ',' ORDER BY a DESC)",
  "SELECT CAST(a AS TEXT), CAST(a AS VARCHAR(10)), CAST(a AS UNSIGNED BIG INT), CAST(a AS)",
  "SELECT EXISTS (SELECT 1), (SELECT 1), (1, 2), (a, b) = (1, 2)",
  "SELECT row_number() OVER (PARTITION BY a ORDER BY b DESC NULLS LAST ROWS BETWEEN 1 PRECEDING AND CURRENT ROW EXCLUDE TIES) FROM t",
  "SELECT sum(a) OVER (ORDER BY a RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW EXCLUDE GROUP) FROM t",
  "SELECT sum(a) OVER (PARTITION BY a GROUPS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) FROM t",
  "SELECT sum(a) OVER w, sum(b) OVER (w ORDER BY a) FROM t WINDOW w AS (PARTITION BY a ORDER BY b)",
  "SELECT CURRENT_DATE, CURRENT_TIME, CURRENT_TIMESTAMP",
  "SELECT RAISE(IGNORE), RAISE(ROLLBACK, 'x'), RAISE(ABORT, 'x'), RAISE(FAIL, 'x')",
  "SELECT a FROM t",
  "SELECT DISTINCT a AS x, tbl.*, * FROM t",
  "SELECT t.a, main.t.a, 't'.'a' FROM t",
  "SELECT 1 WHERE a = 1",
  "SELECT a FROM t WHERE a > 0 GROUP BY a HAVING count(*) > 0 ORDER BY a ASC NULLS LAST LIMIT 10 OFFSET 5",
  "SELECT a FROM t ORDER BY a DESC NULLS FIRST LIMIT 5, 10",
  "SELECT a FROM t INDEXED BY idx WHERE a = 1",
  "SELECT a FROM t NOT INDEXED WHERE a = 1",
  "SELECT a FROM t AS x INDEXED BY idx",
  "SELECT 1 FROM a, b, c",
  "SELECT 1 FROM a JOIN b ON a.x = b.x",
  "SELECT 1 FROM a INNER JOIN b ON a.x = b.x LEFT OUTER JOIN c ON b.y = c.y",
  "SELECT 1 FROM a NATURAL JOIN b LEFT JOIN c USING (x, y)",
  "SELECT 1 FROM a RIGHT JOIN b ON a.x = b.x FULL OUTER JOIN c ON b.y = c.y",
  "SELECT 1 FROM a CROSS JOIN b",
  "SELECT 1 FROM (a JOIN b ON a.x = b.x)",
  "SELECT 1 FROM (a JOIN b ON a.x = b.x) AS j",
  "SELECT 1 FROM (a JOIN b ON a.x = b.x) j",
  "SELECT 1 FROM (a, b)",
  "SELECT 1 FROM (a, b) AS j",
  "SELECT 1 FROM (a) AS x",
  "SELECT 1 FROM ((a JOIN b ON a.x = b.x) AS k) AS j",
  "SELECT 1 FROM c JOIN (a JOIN b ON a.x = b.x) AS j ON c.x = j.x",
  "SELECT 1 FROM (SELECT 2) AS x",
  "SELECT 1 FROM (t)",
  "SELECT 1 FROM json_each('[1,2]') AS j",
  "SELECT 1 FROM main.json_each('[1]')",
  "SELECT 1 FROM a, b JOIN c ON a.x = c.x",
  "SELECT 1 UNION SELECT 2",
  "SELECT 1 UNION ALL SELECT 2 INTERSECT SELECT 3 EXCEPT SELECT 4",
  "VALUES (1, 2), (3, 4)",
  "VALUES (1) UNION VALUES (2)",
  "VALUES (1) UNION SELECT 2 ORDER BY 1 LIMIT 1",
  "WITH c AS (SELECT 1) SELECT * FROM c",
  "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5) SELECT x FROM c",
  "WITH c(x, y) AS MATERIALIZED (SELECT 1, 2), d AS NOT MATERIALIZED (VALUES (3)) SELECT * FROM c, d",
  "INSERT INTO t VALUES (1)",
  "INSERT INTO t VALUES (1), (2), (3)",
  "INSERT INTO t (a, b) VALUES (1, 2)",
  "INSERT INTO t SELECT 1, 2",
  "INSERT INTO t WITH c AS (SELECT 1) SELECT * FROM c",
  "INSERT INTO t DEFAULT VALUES",
  "INSERT OR REPLACE INTO t VALUES (1)",
  "INSERT OR IGNORE INTO main.t (a) VALUES (1)",
  "REPLACE INTO t VALUES (1)",
  "INSERT INTO t AS x (a) VALUES (1)",
  "INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING",
  "INSERT INTO t VALUES (1) ON CONFLICT (a) DO NOTHING",
  "INSERT INTO t VALUES (1) ON CONFLICT (a COLLATE nocase DESC) WHERE a > 0 DO UPDATE SET a = 2, b = 3 WHERE a < 10",
  "INSERT INTO t VALUES (1, 2) ON CONFLICT (a) DO UPDATE SET (a, b) = (2, 3) RETURNING *",
  "INSERT INTO t VALUES (1, 2) ON CONFLICT (a) DO NOTHING ON CONFLICT (b) DO UPDATE SET b = 2",
  "INSERT INTO t VALUES (1) ON CONFLICT (a) DO NOTHING ON CONFLICT DO UPDATE SET a = 2 RETURNING a, b AS c",
  "INSERT INTO t VALUES (1) RETURNING a",
  "WITH c AS (SELECT 1) INSERT INTO t SELECT * FROM c",
  "UPDATE t SET a = 1",
  "UPDATE OR REPLACE main.t AS x INDEXED BY i SET a = 1, (b, c) = (2, 3)",
  "UPDATE t SET a = 1 FROM u JOIN v ON u.id = v.id WHERE t.a = 1",
  "UPDATE t SET a = 1 WHERE a = 2 RETURNING *",
  "WITH c AS (SELECT 1) UPDATE t SET a = 1 WHERE a IN (SELECT * FROM c)",
  "DELETE FROM t",
  "DELETE FROM t AS x NOT INDEXED WHERE a = 1",
  "DELETE FROM t WHERE a = 1 RETURNING a, b",
  "WITH c AS (SELECT 1) DELETE FROM t WHERE a IN (SELECT * FROM c)",
  "CREATE TABLE t (a)",
  "CREATE TABLE t (a INT, b TEXT, c REAL, d BLOB, e NUMERIC)",
  "CREATE TABLE t (a INTEGER NOT NULL, b TEXT DEFAULT 'x', c BLOB DEFAULT x'00', d REAL DEFAULT -1, e TEXT DEFAULT foo, f TEXT DEFAULT \"x\", g TEXT DEFAULT CURRENT_TIMESTAMP)",
  "CREATE TABLE t (a INT DEFAULT (1 + 2), b INT DEFAULT ((1 + 2)), c INT DEFAULT +1, d INT DEFAULT - 1)",
  "CREATE TABLE t (a INTEGER PRIMARY KEY AUTOINCREMENT)",
  "CREATE TABLE t (a INTEGER PRIMARY KEY DESC ON CONFLICT REPLACE)",
  "CREATE TABLE t (a INT UNIQUE ON CONFLICT IGNORE, b INT NOT NULL ON CONFLICT ABORT, c INT NULL)",
  "CREATE TABLE t (a INT CHECK (a > 0), b INT CHECK (b < 10))",
  "CREATE TABLE t (a INT COLLATE nocase, b TEXT COLLATE binary)",
  "CREATE TABLE t (a INT REFERENCES p, b INT REFERENCES p(id) ON DELETE CASCADE ON UPDATE SET NULL)",
  "CREATE TABLE t (a INT REFERENCES p(id) ON DELETE NO ACTION ON UPDATE RESTRICT MATCH FULL NOT DEFERRABLE INITIALLY IMMEDIATE)",
  "CREATE TABLE t (a INT REFERENCES p(id) DEFERRABLE INITIALLY DEFERRED)",
  "CREATE TABLE t (a INT, b INT GENERATED ALWAYS AS (a * 2) STORED)",
  "CREATE TABLE t (a INT, b AS (a + 1) VIRTUAL)",
  "CREATE TABLE t (a INT, CONSTRAINT pk PRIMARY KEY (a))",
  "CREATE TABLE t (a INT, b INT, PRIMARY KEY (a, b COLLATE nocase DESC) ON CONFLICT REPLACE, UNIQUE (b) ON CONFLICT IGNORE, CHECK (a > 0), CONSTRAINT ck CHECK (b > 0), FOREIGN KEY (a, b) REFERENCES p(x, y) ON DELETE SET NULL ON UPDATE CASCADE DEFERRABLE INITIALLY DEFERRED)",
  "CREATE TABLE t (a INT, b INT) WITHOUT ROWID",
  "CREATE TABLE t (a INT, b INT) STRICT",
  "CREATE TABLE t (a INT, b INT) WITHOUT ROWID, STRICT",
  "CREATE TABLE t (a INT, b INT) STRICT, WITHOUT ROWID",
  "CREATE TEMP TABLE IF NOT EXISTS main.t (a INT)",
  "CREATE TABLE main.t AS SELECT 1 AS a",
  "CREATE TABLE t AS WITH c AS (SELECT 1) SELECT * FROM c",
  "CREATE UNIQUE INDEX i ON t (a)",
  "CREATE INDEX IF NOT EXISTS main.i ON t (a COLLATE nocase DESC, b ASC, c + 1) WHERE a > 0 AND b < 10",
  "CREATE VIEW v AS SELECT 1",
  "CREATE TEMP VIEW IF NOT EXISTS main.v AS WITH c AS (SELECT 1) SELECT * FROM c",
  "CREATE VIEW v (x, y) AS SELECT 1, 2",
  "CREATE TRIGGER tr INSERT ON t BEGIN SELECT 1; END",
  "CREATE TRIGGER tr BEFORE INSERT ON t FOR EACH ROW WHEN new.a > 0 BEGIN SELECT 1; END",
  "CREATE TRIGGER tr AFTER UPDATE OF a, b ON t BEGIN UPDATE t SET a = 1; INSERT INTO t VALUES (1); DELETE FROM t WHERE a = 2; SELECT 1; END",
  "CREATE TRIGGER tr INSTEAD OF DELETE ON v BEGIN SELECT 1; END",
  "CREATE TEMP TRIGGER IF NOT EXISTS main.tr AFTER INSERT ON t BEGIN SELECT 1; END",
  "CREATE VIRTUAL TABLE v USING fts5(a, b)",
  "CREATE VIRTUAL TABLE IF NOT EXISTS main.v USING fts5(a, tokenize='porter', b)",
  "DROP TABLE t",
  "DROP TABLE IF EXISTS main.t",
  "DROP INDEX i",
  "DROP VIEW v",
  "DROP TRIGGER tr",
  "ALTER TABLE t RENAME TO u",
  "ALTER TABLE main.t RENAME TO u",
  "ALTER TABLE t RENAME COLUMN a TO b",
  "ALTER TABLE t RENAME a TO b",
  "ALTER TABLE t ADD COLUMN b INT DEFAULT 1",
  "ALTER TABLE t ADD b TEXT NOT NULL",
  "ALTER TABLE t DROP COLUMN a",
  "ALTER TABLE t DROP a",
  "BEGIN",
  "BEGIN DEFERRED TRANSACTION",
  "BEGIN IMMEDIATE",
  "BEGIN IMMEDIATE TRANSACTION",
  "BEGIN EXCLUSIVE TRANSACTION",
  "COMMIT",
  "COMMIT TRANSACTION",
  "END",
  "END TRANSACTION",
  "ROLLBACK",
  "ROLLBACK TRANSACTION",
  "ROLLBACK TO s",
  "ROLLBACK TO SAVEPOINT s",
  "ROLLBACK TRANSACTION TO SAVEPOINT s",
  "SAVEPOINT s",
  "RELEASE s",
  "RELEASE SAVEPOINT s",
  "PRAGMA foreign_keys",
  "PRAGMA foreign_keys = ON",
  "PRAGMA foreign_keys(ON)",
  "PRAGMA main.foreign_keys = 1",
  "PRAGMA cache_size = -2000",
  "PRAGMA journal_mode = WAL",
  "PRAGMA table_info(t)",
  "PRAGMA table_info('t')",
  "PRAGMA table_info = t",
  "PRAGMA integrity_check(10)",
  "PRAGMA busy_timeout = 5000",
  "PRAGMA name = 'x'",
  "EXPLAIN SELECT 1",
  "EXPLAIN QUERY PLAN SELECT 1",
  "ATTACH DATABASE ':memory:' AS aux",
  "DETACH DATABASE aux",
  "VACUUM",
  "VACUUM main",
  "VACUUM temp",
  "VACUUM 'main'",
  "VACUUM INTO ':memory:'",
  "VACUUM main INTO ':memory:'",
  "ANALYZE",
  "ANALYZE main",
  "ANALYZE main.t",
  "REINDEX",
  "REINDEX main.i",
  "-- leading comment\nSELECT 1",
  "SELECT 1 /* block comment */",
  "SELECT 1 -- trailing comment\n"
]

const MALFORMED_ONE: List[Str] = [
  "SELECT 'abc",
  "SELECT \"abc",
  "SELECT [abc",
  "SELECT `abc",
  "SELECT x'0'",
  "SELECT x'zz'",
  "SELECT x'0 0'",
  "SELECT x'00",
  "SELECT 1__2",
  "SELECT 1_",
  "SELECT 1_.5",
  "SELECT 1._5",
  "SELECT 1.5_",
  "SELECT 1e",
  "SELECT 1e+",
  "SELECT 1e-",
  "SELECT 1e_0",
  "SELECT 1abc",
  "SELECT 0x",
  "SELECT 0x_1",
  "SELECT 0x1__2",
  "SELECT 0x1_",
  "SELECT 0x1g",
  "SELECT 0x1p2",
  "SELECT 1$",
  "SELECT 0x10000000000000000",
  "SELECT ?0",
  "SELECT ?32767",
  "SELECT ?999999999999999999999999",
  "SELECT :",
  "SELECT @",
  "SELECT $",
  "SELECT 1 #",
  "SELECT 1 \\",
  "SELECT 1 ===",
  "SELECT 1 !",
  "SELECT 1 +",
  "SELECT 1 -",
  "SELECT 1 *",
  "SELECT 1 /",
  "SELECT 1 %",
  "SELECT 1 =",
  "SELECT 1 <",
  "SELECT 1 AND",
  "SELECT 1 OR",
  "SELECT 1 ||",
  "SELECT 1 ->",
  "SELECT 1 ->>",
  "SELECT",
  "SELECT FROM t",
  "SELECT 1,",
  "SELECT 1,, 2",
  "SELECT 1 FROM",
  "SELECT 1 FROM t WHERE",
  "SELECT 1 GROUP",
  "SELECT 1 GROUP BY",
  "SELECT 1 HAVING",
  "SELECT 1 ORDER",
  "SELECT 1 ORDER BY",
  "SELECT 1 ORDER BY a ASC DESC",
  "SELECT 1 ORDER BY a NULLS",
  "SELECT 1 ORDER BY a NULLS BOGUS",
  "SELECT 1 LIMIT",
  "SELECT 1 LIMIT 1 OFFSET",
  "SELECT 1 LIMIT 1,",
  "SELECT 1 AS",
  "SELECT 1 AS select",
  "SELECT 1 2",
  "SELECT 1 )",
  "SELECT (1",
  "SELECT ()",
  "SELECT (1,",
  "SELECT (1, 2",
  "SELECT SELECT",
  "SELECT FROM",
  "SELECT table",
  "SELECT 1 FROM select",
  "SELECT 1 FROM t x y",
  "SELECT 1 AS a b",
  "SELECT a COLLATE",
  "SELECT a COLLATE select",
  "SELECT a BETWEEN",
  "SELECT a BETWEEN 1",
  "SELECT a BETWEEN 1 AND",
  "SELECT a NOT BETWEEN 1",
  "SELECT a IN",
  "SELECT a IN (",
  "SELECT a IN (1,",
  "SELECT a NOT IN (1",
  "SELECT a IS",
  "SELECT a IS NOT",
  "SELECT a IS NOT DISTINCT",
  "SELECT a IS DISTINCT",
  "SELECT a IS DISTINCT FROM",
  "SELECT a IS NOT DISTINCT FROM",
  "SELECT a LIKE",
  "SELECT a LIKE b ESCAPE",
  "SELECT a NOT",
  "SELECT NOT",
  "SELECT -",
  "SELECT ~",
  "SELECT CASE",
  "SELECT CASE END",
  "SELECT CASE WHEN",
  "SELECT CASE WHEN 1",
  "SELECT CASE WHEN 1 THEN",
  "SELECT CASE WHEN 1 THEN 2",
  "SELECT CASE WHEN 1 THEN 2 WHEN 3",
  "SELECT CASE 1 WHEN 2",
  "SELECT CASE 1 END",
  "SELECT CAST",
  "SELECT CAST(",
  "SELECT CAST(1",
  "SELECT CAST(1 AS",
  "SELECT CAST(1 AS INT",
  "SELECT CAST(1 AS INT(",
  "SELECT CAST(1 AS INT())",
  "SELECT EXISTS",
  "SELECT EXISTS (",
  "SELECT EXISTS (SELECT 1",
  "SELECT RAISE",
  "SELECT RAISE(",
  "SELECT RAISE(1)",
  "SELECT RAISE(ABORT)",
  "SELECT RAISE(IGNORE, 1)",
  "SELECT count(",
  "SELECT count(*) extra extra",
  "SELECT count(DISTINCT)",
  "SELECT sum(a) FILTER",
  "SELECT sum(a) FILTER (",
  "SELECT sum(a) FILTER (WHERE",
  "SELECT sum(a) OVER",
  "SELECT sum(a) OVER (",
  "SELECT sum(a) OVER () extra",
  "SELECT row_number() OVER (ROWS)",
  "SELECT row_number() OVER (ROWS BETWEEN 1 PRECEDING)",
  "SELECT row_number() OVER (RANGE 1)",
  "SELECT row_number() OVER (GROUPS BETWEEN CURRENT ROW AND)",
  "SELECT row_number() OVER (ORDER BY)",
  "SELECT row_number() OVER (PARTITION BY)",
  "SELECT row_number() OVER (EXCLUDE TIES)",
  "SELECT 1 FROM a JOIN",
  "SELECT 1 FROM a JOIN b ON",
  "SELECT 1 FROM a JOIN b USING",
  "SELECT 1 FROM a JOIN b USING (",
  "SELECT 1 FROM a JOIN b USING ()",
  "SELECT 1 FROM a LEFT OUTER b",
  "SELECT 1 FROM a LEFT JOIN",
  "SELECT 1 FROM a NATURAL b",
  "SELECT 1 FROM a NATURAL JOIN",
  "SELECT 1 FROM a CROSS JOIN",
  "SELECT 1 FROM a FULL OUTER JOIN",
  "SELECT 1 FROM (a JOIN b",
  "SELECT 1 FROM (",
  "SELECT 1 FROM (SELECT 2",
  "SELECT 1 FROM a ON x",
  "SELECT 1 FROM a INDEXED",
  "SELECT 1 FROM a INDEXED BY",
  "SELECT 1 FROM a NOT",
  "SELECT 1 FROM a NOT INDEXED extra",
  "SELECT 1 UNION",
  "SELECT 1 UNION ALL",
  "SELECT 1 INTERSECT",
  "SELECT 1 EXCEPT",
  "VALUES",
  "VALUES (",
  "VALUES ()",
  "VALUES (1",
  "VALUES (1,",
  "VALUES (1) ,",
  "WITH",
  "WITH c",
  "WITH c AS",
  "WITH c AS (",
  "WITH c AS (SELECT 1",
  "WITH c AS (SELECT 1)",
  "WITH c AS (SELECT 1) INSERT",
  "WITH c AS (SELECT 1) CREATE TABLE t (a)",
  "WITH RECURSIVE",
  "WITH c(x,) AS (SELECT 1) SELECT 1",
  "INSERT",
  "INSERT INTO",
  "INSERT INTO t",
  "INSERT INTO t VALUES",
  "INSERT INTO t VALUES (",
  "INSERT INTO t VALUES ()",
  "INSERT INTO t VALUES (1,)",
  "INSERT INTO t VALUES (1) x",
  "INSERT INTO t VALUES (1) ON",
  "INSERT INTO t VALUES (1) ON CONFLICT",
  "INSERT INTO t VALUES (1) ON CONFLICT DO",
  "INSERT INTO t VALUES (1) ON CONFLICT DO UPDATE",
  "INSERT INTO t VALUES (1) ON CONFLICT DO UPDATE SET",
  "INSERT INTO t VALUES (1) ON CONFLICT (a) DO UPDATE SET a",
  "INSERT INTO t VALUES (1) ON CONFLICT (a) DO UPDATE SET a =",
  "INSERT INTO t VALUES (1) ON CONFLICT (a) DO NOTHING extra",
  "INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING ON CONFLICT DO UPDATE SET a = 2",
  "INSERT INTO t VALUES (1) ON CONFLICT DO NOTHING ON CONFLICT (a) DO UPDATE SET a = 2",
  "INSERT INTO t DEFAULT",
  "INSERT INTO t DEFAULT VALUES extra",
  "INSERT INTO t x VALUES (1)",
  "INSERT OR BOGUS INTO t VALUES (1)",
  "INSERT INTO t (a,) VALUES (1)",
  "INSERT INTO t (a b) VALUES (1)",
  "REPLACE t VALUES (1)",
  "UPDATE",
  "UPDATE t",
  "UPDATE t SET",
  "UPDATE t SET a",
  "UPDATE t SET a =",
  "UPDATE t SET a = 1,",
  "UPDATE t SET (a,) = (1)",
  "UPDATE t SET (a, b) =",
  "UPDATE OR BOGUS t SET a = 1",
  "UPDATE t SET a = 1 FROM",
  "UPDATE t SET a = 1 WHERE",
  "UPDATE t SET a = 1 RETURNING",
  "UPDATE t SET a = 1 ORDER",
  "UPDATE t SET a = 1 LIMIT",
  "DELETE",
  "DELETE t",
  "DELETE FROM",
  "DELETE FROM t WHERE",
  "DELETE FROM t RETURNING",
  "DELETE FROM t ORDER",
  "DELETE FROM t LIMIT",
  "CREATE",
  "CREATE FOO t",
  "CREATE TABLE",
  "CREATE TABLE t",
  "CREATE TABLE t (",
  "CREATE TABLE t (a",
  "CREATE TABLE t (a INT",
  "CREATE TABLE t ()",
  "CREATE TABLE t (a INT,)",
  "CREATE TABLE t (a INT,, b INT)",
  "CREATE TABLE t (a INT) STRICT WITHOUT ROWID",
  "CREATE TABLE t (a INT) WITHOUT",
  "CREATE TABLE t (a INT) WITHOUT ROWID STRICT",
  "CREATE TABLE t (a INT) STRICT, BOGUS",
  "CREATE TABLE t (a INT DEFAULT)",
  "CREATE TABLE t (a INT DEFAULT ())",
  "CREATE TABLE t (a INT DEFAULT (SELECT 1))",
  "CREATE TABLE t (a INT DEFAULT 1 + 2)",
  "CREATE TABLE t (a INT DEFAULT -)",
  "CREATE TABLE t (a INT CHECK)",
  "CREATE TABLE t (a INT CHECK ())",
  "CREATE TABLE t (a INT PRIMARY)",
  "CREATE TABLE t (a INT PRIMARY KEY ON CONFLICT)",
  "CREATE TABLE t (a INT PRIMARY KEY ON CONFLICT BOGUS)",
  "CREATE TABLE t (a INT PRIMARY KEY AUTOINCREMENT DESC)",
  "CREATE TABLE t (a INT NOT)",
  "CREATE TABLE t (a INT NOT BOGUS)",
  "CREATE TABLE t (a INT NOT NULL ON CONFLICT)",
  "CREATE TABLE t (a INT NOT NULL ON CONFLICT BOGUS)",
  "CREATE TABLE t (a INT UNIQUE ON CONFLICT)",
  "CREATE TABLE t (a INT REFERENCES)",
  "CREATE TABLE t (a INT REFERENCES p ON DELETE)",
  "CREATE TABLE t (a INT REFERENCES p ON DELETE BOGUS)",
  "CREATE TABLE t (a INT REFERENCES p ON UPDATE SET)",
  "CREATE TABLE t (a INT REFERENCES p DEFERRABLE INITIALLY)",
  "CREATE TABLE t (a INT REFERENCES p DEFERRABLE INITIALLY BOGUS)",
  "CREATE TABLE t (a INT GENERATED ALWAYS)",
  "CREATE TABLE t (a INT GENERATED ALWAYS AS",
  "CREATE TABLE t (a INT GENERATED ALWAYS AS (",
  "CREATE TABLE t (a INT GENERATED ALWAYS AS (1)",
  "CREATE TABLE t (a INT GENERATED ALWAYS AS (1) BOGUS)",
  "CREATE TABLE t (a INT AS)",
  "CREATE TABLE t (a INT COLLATE)",
  "CREATE TABLE t (a INT, PRIMARY)",
  "CREATE TABLE t (a INT, PRIMARY KEY)",
  "CREATE TABLE t (a INT, PRIMARY KEY ())",
  "CREATE TABLE t (a INT, PRIMARY KEY (a)",
  "CREATE TABLE t (a INT, UNIQUE (a,) )",
  "CREATE TABLE t (a INT, CHECK)",
  "CREATE TABLE t (a INT, FOREIGN)",
  "CREATE TABLE t (a INT, FOREIGN KEY)",
  "CREATE TABLE t (a INT, FOREIGN KEY (a))",
  "CREATE TABLE t (a INT, FOREIGN KEY (a) REFERENCES)",
  "CREATE TABLE t (a INT, CONSTRAINT)",
  "CREATE TABLE t (a INT, CONSTRAINT c)",
  "CREATE TABLE t (a INT, CONSTRAINT c CHECK)",
  "CREATE TABLE select (a)",
  "CREATE TABLE t AS",
  "CREATE TABLE t AS SELECT",
  "CREATE TABLE t AS VALUES",
  "CREATE UNIQUE TABLE t (a)",
  "CREATE TEMP INDEX i ON t (a)",
  "CREATE INDEX",
  "CREATE INDEX i",
  "CREATE INDEX i ON",
  "CREATE INDEX i ON t",
  "CREATE INDEX i ON t (",
  "CREATE INDEX i ON t ()",
  "CREATE INDEX i ON t (a,)",
  "CREATE INDEX i ON main.t (a)",
  "CREATE INDEX i ON t (a) WHERE",
  "CREATE INDEX IF i ON t (a)",
  "CREATE INDEX i ON t (a) ON CONFLICT",
  "CREATE UNIQUE VIEW v AS SELECT 1",
  "CREATE VIEW",
  "CREATE VIEW v",
  "CREATE VIEW v AS",
  "CREATE VIEW v (",
  "CREATE VIEW v () AS SELECT 1",
  "CREATE VIEW v (a,) AS SELECT 1",
  "CREATE VIEW v AS SELECT",
  "CREATE TRIGGER",
  "CREATE TRIGGER tr",
  "CREATE TRIGGER tr INSERT",
  "CREATE TRIGGER tr INSERT ON",
  "CREATE TRIGGER tr INSERT ON t",
  "CREATE TRIGGER tr ON t BEGIN SELECT 1; END",
  "CREATE TRIGGER tr INSERT ON t BEGIN",
  "CREATE TRIGGER tr INSERT ON t BEGIN END",
  "CREATE TRIGGER tr INSERT ON t BEGIN SELECT 1 END",
  "CREATE TRIGGER tr INSERT ON t BEGIN SELECT 1;",
  "CREATE TRIGGER tr INSERT ON t BEGIN CREATE TABLE x (a); END",
  "CREATE TRIGGER tr INSERT ON t FOR EACH ROW SELECT 1;",
  "CREATE TRIGGER tr UPDATE ON t BEGIN SELECT 1; END",
  "CREATE TRIGGER tr UPDATE OF ON t BEGIN SELECT 1; END",
  "CREATE TRIGGER tr INSERT ON t WHEN BEGIN SELECT 1; END",
  "CREATE TRIGGER tr INSTEAD ON t BEGIN SELECT 1; END",
  "CREATE VIRTUAL TABLE",
  "CREATE VIRTUAL TABLE v",
  "CREATE VIRTUAL TABLE v USING",
  "CREATE VIRTUAL TABLE v USING m(",
  "CREATE VIRTUAL TABLE v USING m(a",
  "CREATE VIRTUAL TABLE v USING m(a,)",
  "DROP",
  "DROP FOO t",
  "DROP TABLE",
  "DROP TABLE IF",
  "DROP TABLE IF EXISTS",
  "DROP TABLE t extra",
  "DROP INDEX IF EXISTS",
  "ALTER",
  "ALTER TABLE",
  "ALTER TABLE t",
  "ALTER TABLE t RENAME",
  "ALTER TABLE t RENAME TO",
  "ALTER TABLE t RENAME COLUMN",
  "ALTER TABLE t RENAME COLUMN a",
  "ALTER TABLE t RENAME a",
  "ALTER TABLE t ADD",
  "ALTER TABLE t ADD COLUMN",
  "ALTER TABLE t ADD COLUMN b",
  "ALTER TABLE t ADD COLUMN b,",
  "ALTER TABLE t DROP",
  "ALTER TABLE t DROP COLUMN",
  "ALTER TABLE t FOO",
  "BEGIN BOGUS",
  "BEGIN TRANSACTION IMMEDIATE",
  "BEGIN IMMEDIATE DEFERRED",
  "COMMIT BOGUS",
  "ROLLBACK BOGUS",
  "ROLLBACK TO",
  "ROLLBACK TO SAVEPOINT",
  "SAVEPOINT",
  "RELEASE",
  "RELEASE SAVEPOINT",
  "PRAGMA",
  "PRAGMA main.",
  "PRAGMA name =",
  "PRAGMA name = +",
  "PRAGMA name = -",
  "PRAGMA name = foo.bar",
  "PRAGMA name = 1 2",
  "PRAGMA name(",
  "PRAGMA name()",
  "PRAGMA name(1",
  "PRAGMA name(1 2)",
  "PRAGMA name = (1)",
  "EXPLAIN",
  "ATTACH",
  "ATTACH 'x'",
  "ATTACH 'x' AS",
  "ATTACH 'x' y",
  "DETACH",
  "DETACH DATABASE",
  "DETACH x y",
  "VACUUM INTO",
  "VACUUM main INTO",
  "VACUUM main extra",
  "VACUUM main.main",
  "VACUUM 1",
  "VACUUM index",
  "VACUUM into into 'x'",
  "VACUUM INTO 'a' INTO 'b'",
  "VACUUM INTO 'a' WHERE 1",
  "SELECT 1 FROM (a JOIN b ON 1) AS",
  "SELECT 1 FROM (a JOIN b ON 1) AS join",
  "SELECT 1 FROM (a JOIN b ON 1) AS x INDEXED BY i",
  "SELECT 1 FROM (a) AS x INDEXED BY i",
  "ANALYZE main.t extra",
  "REINDEX a.b.c",
  "SELECT 1 UNION VALUES (2) ORDER BY 1 LIMIT 2",
  "SELECT 1 + )"
]

const EXTRA_ACCEPTED: List[Str] = [
  "ALTER TABLE t ADD COLUMN a INT NOT NULL DEFAULT 0",
  "ALTER TABLE t ADD a",
  "BEGIN TRANSACTION foo",
  "BEGIN IMMEDIATE TRANSACTION foo",
  "COMMIT TRANSACTION foo",
  "END TRANSACTION foo",
  "ROLLBACK TRANSACTION foo",
  "ROLLBACK TRANSACTION foo TO SAVEPOINT bar",
  "CREATE TABLE a(b, c, UNIQUE(b) CHECK(c > 0))",
  "SELECT * FROM t1 LEFT NATURAL JOIN t2",
  "SELECT * FROM t1 NATURAL LEFT JOIN t2",
  "SELECT * FROM t1 OUTER LEFT JOIN t2",
  "SELECT * FROM t1 LEFT OUTER JOIN t2",
  "SELECT * FROM t1 FULL LEFT JOIN t2",
  "SELECT * FROM t1 LEFT RIGHT JOIN t2",
  "SELECT * FROM t1 CROSS INNER JOIN t2",
  "SELECT * FROM t1 INNER CROSS JOIN t2",
  "SELECT * FROM t1 LEFT LEFT JOIN t2",
  "SELECT * FROM t1 NATURAL NATURAL JOIN t2",
  "SELECT * FROM t1 FULL OUTER JOIN t2",
  "SELECT * FROM t1 NATURAL INNER JOIN t2",
  "SELECT * FROM t1 LEFT NATURAL OUTER JOIN t2",
  "SELECT * FROM t1 OUTER LEFT NATURAL JOIN t2",
  "SELECT * FROM t1 NATURAL LEFT OUTER JOIN t2",
  "SELECT * FROM a, b ON 1",
  "SELECT * FROM a, b USING (x)",
  "SELECT x IN t(1)",
  "SELECT x IN t()",
  "ALTER TABLE t ALTER COLUMN a DROP NOT NULL",
  "ALTER TABLE t ALTER a DROP NOT NULL",
  "ALTER TABLE t ALTER COLUMN a SET NOT NULL",
  "ALTER TABLE t DROP CONSTRAINT x",
  "ALTER TABLE t ADD CONSTRAINT c CHECK (1)",
  "PRAGMA synchronous = ON",
  "PRAGMA synchronous = DELETE",
  "PRAGMA synchronous = DEFAULT",
  "CREATE TABLE c(d TEXT DEFAULT (datetime('now')))",
  "CREATE TABLE c(d TEXT DEFAULT CURRENT_TIMESTAMP)",
  "CREATE TABLE c(d TEXT DEFAULT foo)"
]

const EXTRA_SYNTAX: List[Str] = [
  "COMMIT END",
  "COMMIT END TRANSACTION",
  "UPDATE t SET a = 1 ORDER BY a",
  "UPDATE t SET a = 1 LIMIT 1",
  "UPDATE t SET a = 1 ORDER BY a LIMIT 1",
  "DELETE FROM t ORDER BY a",
  "DELETE FROM t LIMIT 1",
  "DELETE FROM t WHERE a = 1 ORDER BY a LIMIT 2",
  "UPDATE t x SET a = 1",
  "DELETE FROM t x",
  "INSERT INTO t x VALUES (1)",
  "SELECT CAST(1 AS INT(1, 2, 3))",
  "SELECT count(DISTINCT *)",
  "PRAGMA synchronous = WHERE",
  "PRAGMA synchronous = GROUP",
  "PRAGMA synchronous = ORDER",
  "PRAGMA synchronous = JOIN",
  "PRAGMA synchronous = TABLE",
  "PRAGMA synchronous = NULL",
  "PRAGMA synchronous = OR",
  "PRAGMA synchronous = SET",
  "PRAGMA synchronous = COLLATE",
  "PRAGMA synchronous = THEN",
  "CREATE TABLE c(path LEFT TEXT)",
  "CREATE TABLE c(path INNER TEXT)",
  "CREATE TABLE c(path CROSS TEXT)",
  "CREATE TABLE c(path NATURAL TEXT)",
  "CREATE TABLE c(path RIGHT TEXT)",
  "CREATE TABLE c(path FULL TEXT)",
  "CREATE TABLE c(path OUTER TEXT)",
  "CREATE TABLE c(d TEXT DEFAULT datetime('now'))",
  "CREATE TABLE c(d TEXT DEFAULT datetime(('now')))",
  "CREATE TABLE c(d TEXT DEFAULT -datetime('now'))",
  "CREATE TABLE c(d TEXT DEFAULT foo(1))",
  "CREATE TABLE c(d TEXT DEFAULT foo.bar)",
  "SELECT * FROM t1 LEFT INNER JOIN t2",
  "SELECT * FROM t1 CROSS LEFT JOIN t2",
  "SELECT * FROM t1 OUTER JOIN t2",
  "SELECT * FROM t1 NATURAL OUTER JOIN t2",
  "SELECT * FROM t1 OUTER NATURAL JOIN t2",
  "SELECT * FROM t1 CROSS INNER OUTER JOIN t2",
  "SELECT * FROM t1 LEFT OUTER FULL JOIN t2",
  "SELECT * FROM t1 NATURAL LEFT OUTER FULL JOIN t2",
  "SELECT * FROM t1 JOIN JOIN t2",
  "ALTER TABLE t ADD CONSTRAINT c UNIQUE (a)"
]

const GEN_EXPR: List[Str] = [
  "1 + 2 * 3",
  "a + b - c / d % e",
  "a || b || c",
  "a -> 'x' ->> 'y'",
  "a & b | c << 2 >> 1",
  "-a * +b / ~c",
  "a COLLATE nocase || b",
  "a = b AND c <> d OR e IS NULL",
  "a IS DISTINCT FROM b",
  "a IS NOT DISTINCT FROM b",
  "a ISNULL OR b NOTNULL OR c NOT NULL",
  "a LIKE 'x%' ESCAPE '\\'",
  "a NOT LIKE 'x%'",
  "a GLOB 'x*' AND b REGEXP 'y' AND c MATCH 'z'",
  "a BETWEEN 1 AND 2",
  "a NOT BETWEEN 1 + 1 AND 2 * 3",
  "a IN (1, 2, 3)",
  "a NOT IN ()",
  "a IN (SELECT x FROM t)",
  "a = (SELECT max(x) FROM t)",
  "EXISTS (SELECT 1 FROM t WHERE t.x = a)",
  "CASE a WHEN 1 THEN 'x' WHEN 2 THEN 'y' ELSE 'z' END",
  "CASE WHEN a THEN 1 ELSE 2 END",
  "CAST(a AS TEXT)",
  "CAST(a AS DECIMAL(10, 2))",
  "abs(-1) + length('abc')",
  "count(DISTINCT a)",
  "group_concat(a, ',' ORDER BY a DESC)",
  "sum(a) FILTER (WHERE a > 0)",
  "row_number() OVER (PARTITION BY a ORDER BY b DESC NULLS LAST)",
  "sum(a) OVER (ORDER BY a ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING EXCLUDE CURRENT ROW)",
  "sum(a) OVER (RANGE BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)",
  "sum(a) OVER (GROUPS 1 PRECEDING EXCLUDE GROUP)",
  "CURRENT_TIMESTAMP",
  "CURRENT_DATE, CURRENT_TIME",
  "'a''b' || \"col\"",
  "x'00ff'",
  "1_000 + 0x1_F + 0xFFFFFFFFFFFFFFFF",
  "9223372036854775808 + 1.5e2 + .5 + 1.",
  "?:a",
  "?",
  "?"
]

proc main() {
  var statements: List[Str] = []
  for item in VALID_ONE {
    statements += [item]
  }
  for item in MALFORMED_ONE {
    statements += [item]
  }
  for item in EXTRA_ACCEPTED {
    statements += [item]
  }
  for item in EXTRA_SYNTAX {
    statements += [item]
  }
  for expr in GEN_EXPR {
    statements += ["SELECT " + expr]
    statements += ["SELECT " + expr + " FROM t"]
    statements += ["SELECT 1 WHERE " + expr]
    statements += ["SELECT " + expr + " AS out"]
    statements += ["SELECT " + expr + " )"]
  }
  for bad_tail in [" )", " +", " FROM", " AS", " =", " AND", " ,"] {
    statements += ["SELECT 1" + bad_tail]
  }

  let demo_actual: List[Str] = ["accept", "syntax", "unsupported:table-valued function in IN", "accept", "syntax"]
  let demo_expected: List[Str] = ["accept", "syntax", "accept", "syntax", "syntax"]
  var demo_reported: List[Str] = []
  var di = 0
  while di < demo_actual.len() {
    if !verdict_agrees(demo_actual[di], demo_expected[di]) {
      demo_reported += [f"index {di}: expected {demo_expected[di]}, got {demo_actual[di]}"]
    }
    di = di + 1
  }
  if demo_reported.len() != 1 {
    fail "deliberate comparison did not report exactly one mismatch"
  }
  print f"deliberate mismatch reported: {demo_reported[0]}"

  var total = 0
  var ref_accepts = 0
  var ref_syntaxes = 0
  var unsupported_count = 0
  var features: List[Str] = []
  var disagreements = 0
  var tail_failures = 0
  var shown = 0
  for item in statements {
    let variants: List[Str] = [item, item + ";", item + "; SELECT 1"]
    var vi = 0
    while vi < 3 {
      let sql = variants[vi]
      let ours = our_verdict(sql)
      let base = verdict_base(ours)
      let reference = reference_verdict(sql)
      total = total + 1
      if reference == "accept" {
        ref_accepts = ref_accepts + 1
      } else if reference == "syntax" {
        ref_syntaxes = ref_syntaxes + 1
      }
      if base == "unsupported" {
        unsupported_count = unsupported_count + 1
        let feature = unsupported_feature(ours)
        if !(feature in features) {
          features += [feature]
        }
      }
      let bad = !verdict_agrees(ours, reference)
      if vi == 2 and base == "accept" and !our_tail_check(sql) {
        tail_failures = tail_failures + 1
        if shown < 80 {
          print f"TAIL {sql}"
          shown = shown + 1
        }
      }
      if bad {
        disagreements = disagreements + 1
        if shown < 80 {
          print f"DISAGREE ours={ours} reference={reference} :: {sql}"
          shown = shown + 1
        }
      }
      vi = vi + 1
    }
  }
  print f"corpus statements {statements.len()}, comparisons {total}: reference accepted {ref_accepts}, reference syntax errors {ref_syntaxes}, unsupported {unsupported_count}, tail failures {tail_failures}, disagreements {disagreements}"

  let mut_db = sqlite.memory()?
  for ddl in MUTATION_SCHEMA {
    let _ = mut_db.execute(ddl)?
  }
  var mutation_base: List[Str] = []
  for item in statements {
    if reference_mutation_verdict_with(mut_db, item) == "accept" {
      mutation_base += [item]
    }
  }
  print f"mutation base statements {mutation_base.len()}"
  let base_count = mutation_base.len()
  var seed = 20261224
  var mut_count = 0
  var mut_attempts = 0
  var mut_accepts = 0
  var mut_syntaxes = 0
  var mut_undecided = 0
  var mut_unsupported = 0
  var mut_disagreements = 0
  while mut_count < 3000 and mut_attempts < 20000 {
    mut_attempts = mut_attempts + 1
    let r1 = next_rand(seed)
    seed = r1.state
    let base_sql = mutation_base[r1.value % base_count]
    let toks = token.tokenize(base_sql)
    let n = toks.len() - 1
    if n > 0 {
      let r2 = next_rand(seed)
      seed = r2.state
      let r3 = next_rand(seed)
      seed = r3.state
      let r4 = next_rand(seed)
      seed = r4.state
      var op = r2.value % 5
      if op == 2 and n < 2 {
        op = 1
      }
      let mutated = mutate_sql(base_sql, toks, op, r3.value % n, r4.value)
      if mutated.trim().byte_len() > 0 {
        mut_count = mut_count + 1
        let prefixed = "EXPLAIN " + mutated
        let ours = our_verdict(prefixed)
        if verdict_base(ours) == "unsupported" {
          mut_unsupported = mut_unsupported + 1
          let feature = unsupported_feature(ours)
          if !(feature in features) {
            features += [feature]
          }
        }
        let reference = reference_mutation_verdict_with(mut_db, mutated)
        if reference == "accept" {
          mut_accepts = mut_accepts + 1
        } else if reference == "syntax" {
          mut_syntaxes = mut_syntaxes + 1
        } else if reference == "undecided" {
          mut_undecided = mut_undecided + 1
        }
        if reference != "undecided" and !verdict_agrees(ours, reference) {
          mut_disagreements = mut_disagreements + 1
          if mut_disagreements <= 30 {
            print f"MUT-DISAGREE ours={ours} reference={reference} :: {mutated}"
          }
        }
      }
    }
  }
  print f"mutations checked {mut_count}: reference accepted {mut_accepts}, reference syntax errors {mut_syntaxes}, undecided {mut_undecided}, unsupported {mut_unsupported}, disagreements {mut_disagreements}"
  print f"unsupported total {unsupported_count + mut_unsupported}: corpus {unsupported_count}, mutations {mut_unsupported}"
  let feature_text = features.join(", ")
  print f"unsupported features ({features.len()}): {feature_text}"
  if statements.len() < 400 {
    fail "corpus has fewer than 400 statements"
  }
  if ref_accepts == 0 or ref_syntaxes == 0 {
    fail "corpus must contain both valid and malformed statements"
  }
  if disagreements > 0 or tail_failures > 0 {
    fail "differential disagreement"
  }
  if mut_count < 3000 {
    fail "fewer than 3000 mutations"
  }
  if mut_undecided * 10 >= mut_count {
    fail "undecided mutations are not below 10 percent"
  }
  if mut_disagreements > 0 {
    fail "mutation disagreement"
  }
  print "deliberate wrong verdict reported: yes"
}

