##! Oracle-backed edge cases for the tractability paths: index equality, range, IN and IS NULL probes, index affinity and collation conversion, descending and multi-column indexes, partial and expression indexes, correlated single-table subquery precompute, hash joins with WHERE pushdown and outer joins, and hash-based DISTINCT and GROUP BY over collations and numeric equivalence.

use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use sqlite

type Bind = Union[Int, Float, Str, Bytes, Bool]?
type SqlCell = Union[Int, Float, Str, Bytes]?
type Case = {sql: Str, ordered: Bool}
type Tally = {comparisons: Int, mismatches: Int, reported: Int}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000000)
}

pure to_db_error(error: Error) -> failure.DbError {
  match error {
    failure.DbError.Sql {message} => failure.DbError.Sql(message: message),
    failure.DbError.Unsupported {feature, message} => failure.DbError.Unsupported(feature: feature, message: message),
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "stream error"),
  }
}

proc parse_one(sql: Str) -> Result[ast.Parsed, failure.DbError] {
  let maybe = parser.parse_next(sql, limits())?
  if maybe == null { return Err(failure.DbError.Sql(message: "empty statement")) }
  Ok(maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""))
}

proc exec_one(connection: conn.Connection, sql: Str) -> Result[conn.Connection, failure.DbError] {
  let parsed = parse_one(sql)?
  let called = engine.execute(connection, parsed, [])?
  let attempt = try {
    for _row in called.cursor.rows {}
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(called.connection),
    Err(error) => Err(to_db_error(error)),
  }
}

proc run_native(connection: conn.Connection, sql: Str) -> Result[List[List[value.Value]], failure.DbError> {
  let parsed = parse_one(sql)?
  let called = engine.execute(connection, parsed, [])?
  var rows: List[List[value.Value]] = []
  let attempt = try {
    for row in called.cursor.rows { rows += [row] }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(rows),
    Err(error) => Err(to_db_error(error)),
  }
}

pure cell_to_value(cell: SqlCell) -> value.Value {
  if cell == null { return value.SqlNull }
  let dynamic: Any = cell
  if dynamic is Int { return value.SqlInt(dynamic) }
  if dynamic is Float { return value.SqlReal(dynamic) }
  if dynamic is Str { return value.SqlText(bytes.from_text(dynamic)) }
  if dynamic is Bytes { return value.SqlBlob(dynamic) }
  value.SqlNull
}

pure show_value(item: value.Value) -> Str {
  match item {
    value.SqlNull => "n",
    value.SqlInt(integer) => f"i:{integer}",
    value.SqlReal(real_value) => "r:" + (bytes.pack_float(real_value, "binary64", "big") ?? b"").hex(),
    value.SqlText(data) => "t:" + data.hex(),
    value.SqlBlob(data) => "b:" + data.hex(),
  }
}

pure row_text(row: List[value.Value]) -> Str {
  var parts: List[Str] = []
  for item in row { parts += [show_value(item)] }
  parts.join("|")
}

pure rows_match(left: List[List[value.Value]], right: List[List[value.Value]], ordered: Bool) -> Bool {
  if left.len() != right.len() { return false }
  var left_lines: List[Str] = []
  var right_lines: List[Str] = []
  for row in left { left_lines += [row_text(row)] }
  for row in right { right_lines += [row_text(row)] }
  if !ordered {
    left_lines = left_lines |> sort()
    right_lines = right_lines |> sort()
  }
  var index = 0
  while index < left_lines.len() {
    if left_lines[index] != right_lines[index] { return false }
    index += 1
  }
  true
}

proc compare_case(tally_in: Tally, connection: conn.Connection, oracle, item: Case) -> Result[Tally] {
  var tally = tally_in
  let native = run_native(connection, item.sql)?
  let result = oracle.query(item.sql, [])?
  var expected: List[List[value.Value]] = []
  for row in result.rows {
    var values: List[value.Value] = []
    for cell in row { values += [cell_to_value(cell)] }
    expected += [values]
  }
  tally.comparisons += 1 + expected.len()
  if !rows_match(native, expected, item.ordered) {
    tally.mismatches += 1
    if tally.reported < 12 {
      tally.reported += 1
      print f"MISMATCH sql={item.sql}"
      print f"  native_rows={native.len()} oracle_rows={expected.len()}"
    }
  }
  Ok(tally)
}

proc check_cases(connection: conn.Connection, oracle, cases: List[Case]) -> Result[Tally] {
  var tally = Tally(comparisons: 0, mismatches: 0, reported: 0)
  for item in cases {
    tally = compare_case(tally, connection, oracle, item)?
  }
  Ok(tally)
}

pure q(sql: Str, ordered: Bool) -> Case {
  Case(sql: sql, ordered: ordered)
}

proc main() {
  let setup: List[Str] = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, a INTEGER, b REAL, c TEXT COLLATE NOCASE, d TEXT COLLATE RTRIM)",
    "INSERT INTO t VALUES(1,1,1.0,'x','y')",
    "INSERT INTO t VALUES(2,1,1.5,'X','y ')",
    "INSERT INTO t VALUES(3,2,NULL,'Y','y  ')",
    "INSERT INTO t VALUES(4,3,2.5,NULL,'z')",
    "INSERT INTO t VALUES(5,3,3.0,'z',NULL)",
    "INSERT INTO t VALUES(6,5,4.5,'b','b')",
    "INSERT INTO t VALUES(7,NULL,NULL,'a','a')",
    "INSERT INTO t VALUES(8,7,7.0,'7','7')",
    "INSERT INTO t VALUES(9,2,2.0,'x','x')",
    "INSERT INTO t VALUES(10,3,2.5,'X ','x ')",
    "INSERT INTO t VALUES(11,3,NULL,'y','y')",
    "INSERT INTO t VALUES(12,9,9.0,'abc',NULL)",
    "CREATE INDEX ta ON t(a)",
    "CREATE INDEX tbc ON t(b, c)",
    "CREATE INDEX tc_desc ON t(c DESC, a DESC)",
    "CREATE INDEX td ON t(d)",
    "CREATE INDEX tpart ON t(a) WHERE a IS NOT NULL",
    "CREATE INDEX texpr ON t(a + 1)",
    "CREATE TABLE u(id INTEGER PRIMARY KEY, k INTEGER, v INTEGER)",
    "INSERT INTO u VALUES(1,1,10),(2,1,20),(3,2,30),(4,2,40),(5,3,50),(6,3,60),(7,5,70),(8,5,80),(9,7,90),(10,9,100)",
    "CREATE TABLE j1(id INTEGER PRIMARY KEY, k INTEGER, tag TEXT)",
    "INSERT INTO j1 VALUES(1,1,'a'),(2,1,'b'),(3,2,'a'),(4,NULL,'c'),(5,3,'b'),(6,4,'a')",
    "CREATE TABLE j2(id INTEGER PRIMARY KEY, k INTEGER, tag TEXT)",
    "INSERT INTO j2 VALUES(1,1,'a'),(2,1,'b'),(3,1,'b'),(4,2,'a'),(5,NULL,'a'),(6,5,'b'),(7,2,'c')",
    "CREATE TABLE big(id INTEGER PRIMARY KEY, k INTEGER)",
    "INSERT INTO big VALUES(1,10),(2,20),(3,30)",
    "CREATE TABLE dflt(id INTEGER PRIMARY KEY, a INTEGER DEFAULT 7, b REAL DEFAULT 2.5, c TEXT DEFAULT 'z', d TEXT)",
    "INSERT INTO dflt(id) VALUES(1),(4)",
    "INSERT INTO dflt(id,a,b,c,d) VALUES(2,9,1,'q','w')",
    "INSERT INTO dflt(id,a) VALUES(3,11)",
    "CREATE INDEX dflt_a ON dflt(a)",
    "CREATE TABLE wideints(id INTEGER PRIMARY KEY, n INTEGER, r REAL)",
    "INSERT INTO wideints VALUES(1,0,0.0),(2,1,1.0),(3,300,300.0),(4,100000,100000.0),(5,-100000,-100000.0),(6,4000000000,4000000000.0),(7,-4000000000,-4000000000.0),(8,9223372036854775807,9223372036854775807.0)",
    "CREATE INDEX wideints_n ON wideints(n)",
    "CREATE TABLE wr(k INTEGER PRIMARY KEY, a TEXT, b REAL, c INTEGER) WITHOUT ROWID",
    "INSERT INTO wr VALUES(1,'x',0.0,100000),(2,'y',1.0,4000000000),(3,'z',2.5,-100000)"
  ]
  var all_setup: List[Str] = setup
  var chain_tables = 30
  var chain_index = 0
  while chain_index < chain_tables {
    all_setup += [f"CREATE TABLE q{chain_index}(a{chain_index} INTEGER, b{chain_index} INTEGER)"]
    all_setup += [f"INSERT INTO q{chain_index} VALUES(1,{chain_index % 3}),(2,{(chain_index + 1) % 3}),(3,{(chain_index + 2) % 3})"]
    chain_index += 1
  }
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  for statement in all_setup {
    connection = exec_one(connection, statement)?
  }
  let oracle = sqlite.memory()?
  for statement in all_setup {
    let _ = oracle.execute(statement)?
  }
  var index_cases: List[Case] = [
    q("SELECT id FROM t WHERE a = 2 ORDER BY id", true),
    q("SELECT id FROM t WHERE a = '7' ORDER BY id", true),
    q("SELECT id FROM t WHERE a = 'abc' ORDER BY id", true),
    q("SELECT id FROM t WHERE a = 1.0 ORDER BY id", true),
    q("SELECT id FROM t WHERE a = -1 ORDER BY id", true),
    q("SELECT id FROM t WHERE a < 3 ORDER BY id", true),
    q("SELECT id FROM t WHERE a <= 3 ORDER BY id", true),
    q("SELECT id FROM t WHERE a > 2 ORDER BY id DESC", true),
    q("SELECT id FROM t WHERE a >= 2 AND a < 5 ORDER BY id", true),
    q("SELECT id FROM t WHERE a BETWEEN 2 AND 3 ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (1, 3, 9, NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE a IS NULL ORDER BY id", true),
    q("SELECT id FROM t WHERE a IS NULL AND b IS NULL ORDER BY id", true),
    q("SELECT id FROM t WHERE a = 3 AND b = 2.5 ORDER BY id", true),
    q("SELECT id FROM t WHERE b = 1 ORDER BY id", true),
    q("SELECT id FROM t WHERE b < 2 ORDER BY id", true),
    q("SELECT id FROM t WHERE b IS NULL ORDER BY id", true),
    q("SELECT id FROM t WHERE c = 'x' ORDER BY id", true),
    q("SELECT id FROM t WHERE c = 'X' ORDER BY id", true),
    q("SELECT id FROM t WHERE c IN ('x', 'y') ORDER BY id", true),
    q("SELECT id FROM t WHERE c < 'b' ORDER BY id", true),
    q("SELECT id FROM t WHERE c >= 'b' ORDER BY id", true),
    q("SELECT id FROM t WHERE d = 'y' ORDER BY id", true),
    q("SELECT id FROM t WHERE d IS NULL ORDER BY id", true),
    q("SELECT id FROM t WHERE b = 2.5 AND c = 'x' ORDER BY id", true),
    q("SELECT id FROM t WHERE b = 2.5 AND c >= 'b' ORDER BY id", true),
    q("SELECT id FROM t WHERE c = 'x' ORDER BY id DESC", true),
    q("SELECT id FROM t WHERE a + 1 = 4 ORDER BY id", true),
    q("SELECT id FROM t WHERE a = 2 OR a = 5 ORDER BY id", true),
    q("SELECT COUNT(*) FROM (SELECT DISTINCT c FROM t)", true),
    q("SELECT DISTINCT d FROM t ORDER BY d", true),
    q("SELECT DISTINCT a FROM t ORDER BY a", true),
    q("SELECT a, COUNT(*) FROM t GROUP BY a ORDER BY a", true),
    q("SELECT COUNT(*) FROM (SELECT c, COUNT(*) FROM t GROUP BY c)", true),
    q("SELECT COUNT(*) FROM (SELECT DISTINCT d FROM t)", true),
    q("SELECT id, (SELECT COUNT(*) FROM u WHERE u.k < t.a) FROM t ORDER BY id", true),
    q("SELECT id FROM t WHERE EXISTS(SELECT 1 FROM u WHERE u.k = t.a) ORDER BY id", true),
    q("SELECT id FROM t WHERE (SELECT COUNT(*) FROM u WHERE u.k = t.a) > 1 ORDER BY id", true),
    q("SELECT j1.id, j2.id FROM j1, j2 WHERE j1.k = j2.k ORDER BY 1, 2", true),
    q("SELECT j1.id, j2.id FROM j1, j2 WHERE j1.k = j2.k AND j1.k = 1 ORDER BY 1, 2", true),
    q("SELECT j1.id, j2.id FROM j1 LEFT JOIN j2 ON j1.k = j2.k WHERE j2.id IS NULL ORDER BY 1, 2", true),
    q("SELECT j1.id, j2.id FROM j1 LEFT JOIN j2 ON j1.k = j2.k AND j2.tag = 'b' ORDER BY 1, 2", true),
    q("SELECT j1.id, j2.id FROM j1 RIGHT JOIN j2 ON j1.k = j2.k ORDER BY 1, 2", true),
    q("SELECT j1.id, j2.id FROM j1, j2 WHERE j1.k = j2.k AND j1.tag = j2.tag ORDER BY 1, 2", true),
    q("SELECT id, (SELECT max(c) FROM t AS x WHERE x.a < t.a) FROM t ORDER BY id", true),
    q("SELECT id, (SELECT min(b) FROM t AS x WHERE x.a = t.a) FROM t ORDER BY id", true),
    q("SELECT id, (SELECT sum(a) FROM t AS x WHERE x.a > t.a) FROM t ORDER BY id", true),
    q("SELECT id, (SELECT avg(b) FROM t AS x WHERE x.a > t.a) FROM t ORDER BY id", true),
    q("SELECT id, (SELECT count(b) FROM t AS x WHERE x.a > t.a) FROM t ORDER BY id", true),
    q("SELECT id, (SELECT count(c) FROM t AS x WHERE x.c = t.c) FROM t ORDER BY id", true),
    q("SELECT id, (SELECT max(c) FROM t AS x WHERE x.d = t.d) FROM t ORDER BY id", true),
    q("SELECT id, (SELECT min(d) FROM t AS x WHERE x.a > t.a) FROM t ORDER BY id", true),
    q("SELECT id, (SELECT max(a + 1) FROM t AS x WHERE x.a > t.a) FROM t ORDER BY id", true),
    q("SELECT id, (SELECT sum(a) FROM t AS x WHERE x.a > t.a AND x.b > t.b) FROM t ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (SELECT a FROM t WHERE b > 2) ORDER BY id", true),
    q("SELECT id FROM t WHERE a NOT IN (SELECT a FROM t WHERE b > 2) ORDER BY id", true),
    q("SELECT id FROM t WHERE c IN (SELECT c FROM t WHERE a > 2) ORDER BY id", true),
    q("SELECT id FROM t WHERE d IN (SELECT d FROM t WHERE a < 5) ORDER BY id", true),
    q("SELECT id FROM t WHERE c IN (SELECT c FROM t WHERE a = 99) ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (SELECT b FROM t WHERE b IS NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE a NOT IN (SELECT b FROM t WHERE b IS NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (SELECT c FROM t WHERE c IS NOT NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE c IN (SELECT a FROM t WHERE a IS NOT NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE (a, b) IN (SELECT a, b FROM t WHERE a > 2) ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (SELECT b FROM t WHERE b > 2 AND b < 4) ORDER BY id", true),
    q("SELECT CAST(a AS TEXT), CAST(c AS INTEGER), CAST(NULL AS REAL) FROM t ORDER BY id", true),
    q("SELECT id FROM t WHERE CAST(a AS TEXT) = '1' ORDER BY id", true),
    q("SELECT id FROM t WHERE CAST(c AS INTEGER) > 0 ORDER BY id", true),
    q("SELECT q0.a0, q1.a1, q2.a2, q3.a3, q4.a4 FROM q0, q1, q2, q3, q4 WHERE b2 = a0 AND b3 = a2 AND b3 = a1 AND b4 = a3 ORDER BY 1, 2, 3, 4, 5", true),
    q("SELECT q0.a0, q2.a2, q1.a1, q3.a3, q4.a4 FROM q0, q2, q1, q3, q4 WHERE b2 = a0 AND b1 = a2 AND b3 = a1 AND b3 = a2 AND b4 = a3 ORDER BY 1, 2, 3, 4, 5", true),
    q("SELECT id FROM t WHERE a IN (1, 1.0, 3, '7', NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE b IN (1, 1.0, 2.5, 3, 9.0, NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE c IN ('x', 'X', 'y', '7', NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE d IN ('y', 'z', 'x', NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE a NOT IN (1, 2.0, NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE c NOT IN ('x', 'Z', NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE (a = 1 AND b = 1.0) OR (a = 2 AND b IS NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE 1 AND a = 2 ORDER BY id", true),
    q("SELECT id FROM t WHERE 0 OR a = 2 ORDER BY id", true),
    q("SELECT id FROM t WHERE 1 OR a = 99 ORDER BY id", true),
    q("SELECT id FROM t WHERE 0 AND a = 99 ORDER BY id", true),
    q("SELECT id FROM t WHERE NOT (0) ORDER BY id", true),
    q("SELECT id FROM t WHERE NOT (a = 1 OR b = 1.0) ORDER BY id", true),
    q("SELECT id FROM t WHERE a IS TRUE ORDER BY id", true),
    q("SELECT id FROM t WHERE a IS NOT TRUE ORDER BY id", true),
    q("SELECT id FROM t WHERE a = 2 AND (b BETWEEN 1 AND 3 OR c = 'Y') ORDER BY id", true),
    q("SELECT id FROM t WHERE b BETWEEN 1.5 AND 3.0 ORDER BY id", true),
    q("SELECT id FROM t WHERE c BETWEEN 'a' AND 'y' ORDER BY id", true),
    q("SELECT id FROM t WHERE d BETWEEN 'x' AND 'y' ORDER BY id", true),
    q("SELECT id FROM t LIMIT 0", true),
    q("SELECT id FROM t WHERE a > 0 ORDER BY id LIMIT 3 OFFSET 2", true),
    q("SELECT id FROM t WHERE a > 0 ORDER BY id DESC LIMIT 4 OFFSET 1", true),
    q("SELECT id FROM t WHERE a > 0 LIMIT 0", true),
    q("SELECT id FROM t WHERE a > 0 OR b IS NULL ORDER BY id LIMIT 3 OFFSET 2", true),
    q("SELECT DISTINCT c FROM t ORDER BY c LIMIT 2 OFFSET 1", true),
    q("SELECT id FROM t WHERE a IS NOT NULL ORDER BY id LIMIT 2 OFFSET 3", true),
    q("SELECT id FROM t WHERE a > 0 OR b IS NULL ORDER BY id DESC LIMIT 5", true),
    q("SELECT id FROM t WHERE a > 0 AND c NOT IN ('x', NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE b + 1 > 3 AND (a * 2 = 6 OR c = 'b') ORDER BY id", true),
    q("SELECT id, a * 2, CASE WHEN a > 2 THEN c ELSE d END FROM t WHERE a IS NOT NULL ORDER BY id", true),
    q("SELECT id FROM t WHERE abs(a - 3) <= 1 ORDER BY id", true),
    q("SELECT id FROM t WHERE a > 2 ORDER BY id LIMIT 2 OFFSET 1", true),
    q("SELECT id FROM t WHERE c > x'' ORDER BY id", true),
    q("SELECT id FROM t WHERE c < x'' ORDER BY id", true),
    q("SELECT id FROM t WHERE c = x'78' ORDER BY id", true),
    q("SELECT id FROM t WHERE c < x'78' ORDER BY id", true),
    q("SELECT id FROM t WHERE x'' > c ORDER BY id", true),
    q("SELECT id FROM t WHERE a > x'' ORDER BY id", true),
    q("SELECT id FROM t WHERE a < x'' ORDER BY id", true),
    q("SELECT id FROM t WHERE a IS x'' ORDER BY id", true),
    q("SELECT id FROM t WHERE c IS NOT x'' ORDER BY id", true),
    q("SELECT id FROM t WHERE c IN (x'', x'78', 'x') ORDER BY id", true),
    q("SELECT id FROM t WHERE c NOT IN (x'', NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE c BETWEEN x'' AND x'ff' ORDER BY id", true),
    q("SELECT id FROM t WHERE c COLLATE NOCASE > x'' ORDER BY id", true),
    q("SELECT id FROM t WHERE CAST(c AS BLOB) > x'' ORDER BY id", true),
    q("SELECT id FROM t WHERE x'01' < x'02' ORDER BY id", true),
    q("SELECT id FROM t WHERE x'' < NULL ORDER BY id", true),
    q("SELECT id FROM t WHERE a < '2' ORDER BY id", true),
    q("SELECT id FROM t WHERE b < '3' ORDER BY id", true),
    q("SELECT id FROM t WHERE c COLLATE NOCASE IN (SELECT c FROM t WHERE a > 2) ORDER BY id", true),
    q("SELECT id FROM t WHERE c IN (SELECT c COLLATE NOCASE FROM t WHERE a > 2) ORDER BY id", true),
    q("SELECT id FROM t WHERE CAST(a AS TEXT) IN (SELECT c FROM t WHERE c IS NOT NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE (a + 1) IN (SELECT a FROM t WHERE a IS NOT NULL) ORDER BY id", true),
    q("SELECT id FROM t WHERE b IN (SELECT a FROM t) ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (SELECT c FROM t) ORDER BY id", true),
    q("SELECT id FROM t WHERE a NOT IN (SELECT b FROM t WHERE b > 100) ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (SELECT b FROM t WHERE b > 100) ORDER BY id", true),
    q("SELECT id FROM t WHERE (a IS NULL) IN (SELECT 1) ORDER BY id", true),
    q("SELECT id FROM t WHERE (a = 1) IN (SELECT 1) ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (SELECT b FROM t WHERE b > 2) AND (c = 'x' OR a > 2) ORDER BY id", true),
    q("SELECT id FROM t WHERE (a IN (SELECT a FROM t WHERE a > 2) OR b IS NULL) AND NOT (c IN (SELECT c FROM t WHERE c IS NOT NULL)) ORDER BY id", true),
    q("SELECT id FROM t WHERE t.a IN (SELECT u.k FROM u WHERE u.v > 30) ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (SELECT k FROM u WHERE v = 10 OR v = 50) ORDER BY id", true),
    q("SELECT id FROM t WHERE c IN (SELECT d FROM t WHERE a < 5) ORDER BY id", true),
    q("SELECT id FROM t WHERE d IN (SELECT d FROM t WHERE d IS NOT NULL AND a > 1) OR a IS NULL ORDER BY id", true),
    q("SELECT id, a IN (SELECT b FROM t) FROM t ORDER BY id", true),
    q("SELECT id FROM t WHERE a IN (SELECT x.a FROM t AS x WHERE x.a = t.a + 1) ORDER BY id", true),
    q("SELECT id FROM t WHERE a NOT IN (SELECT x.a FROM t AS x WHERE x.a = t.a + 1) ORDER BY id", true),
    q("SELECT id, a, b, c, d FROM dflt ORDER BY id", true),
    q("SELECT id FROM dflt WHERE a = 7 ORDER BY id", true),
    q("SELECT id FROM dflt WHERE b = 2.5 ORDER BY id", true),
    q("SELECT id FROM dflt WHERE id = 1", true),
    q("SELECT id, a FROM dflt WHERE a > 7 ORDER BY id", true),
    q("SELECT id FROM dflt WHERE id > 0 ORDER BY id LIMIT 2", true),
    q("SELECT id FROM dflt WHERE a = 7 AND id > 0 ORDER BY id", true),
    q("SELECT id, n, r, typeof(n), typeof(r) FROM wideints ORDER BY id", true),
    q("SELECT id FROM wideints WHERE n >= 100000 ORDER BY n", true),
    q("SELECT id FROM wideints WHERE n = 4000000000 ORDER BY id", true),
    q("SELECT id FROM wideints WHERE n < 0 ORDER BY id DESC", true),
    q("SELECT id FROM wideints WHERE n BETWEEN 300 AND 4000000000 ORDER BY id", true),
    q("SELECT id FROM wideints WHERE n = 9223372036854775807", true),
    q("SELECT id FROM wideints WHERE n IS NOT NULL ORDER BY id LIMIT 3", true),
    q("SELECT id, r, typeof(r) FROM wideints WHERE r = 1.0 ORDER BY id", true),
    q("SELECT id FROM wideints WHERE n = 100000 OR n = -100000 ORDER BY id", true),
    q("SELECT k, a, b, c, typeof(b) FROM wr ORDER BY k", true),
    q("SELECT k FROM wr WHERE k = 2", true),
    q("SELECT k FROM wr WHERE c >= 100000 ORDER BY k", true)
  ]
  var from_even: List[Str] = []
  var from_odd: List[Str] = []
  var chain_term = 0
  while chain_term < chain_tables {
    if chain_term % 2 == 0 {
      from_even += [f"q{chain_term}"]
    } else {
      from_odd += [f"q{chain_term}"]
    }
    chain_term += 1
  }
  var big_from = from_even + from_odd
  var chain_where: List[Str] = []
  chain_term = 1
  while chain_term < chain_tables {
    chain_where += [f"b{chain_term} = a{chain_term - 1}"]
    chain_term += 1
  }
  chain_where += ["a29 = 2"]
  index_cases += [q("SELECT COUNT(*) FROM " + big_from.join(",") + " WHERE " + chain_where.join(" AND "), true)]
  let tally = check_cases(connection, oracle, index_cases)?
  print f"tractability_queries={tally.comparisons} mismatches={tally.mismatches}"
  if tally.mismatches > 0 {
    print "TRACTABILITY REFERENCE FAILED"
    exit 1
  }
  print "TRACTABILITY REFERENCE PASSED"
  exit 0
}
