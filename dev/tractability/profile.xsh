##! Tractability profile scenarios: synthetic databases matching the pathological
##! sqllogictest corpus shapes. Each scenario builds the same schema and data in the
##! native engine and SQLite 3.54.1, checks every query result against SQLite with exact
##! storage classes, and reports elapsed milliseconds against a recorded budget.

use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser as sql_parser
use sqlite

type SqlCell = Union[Int, Float, Str, Bytes]?
type QueryCase = {sql: Str, ordered: Bool}
enum ScenarioKind { ScenarioSelect1, ScenarioIndex, ScenarioJoin, ScenarioCorrelated, ScenarioHash, ScenarioRandom, ScenarioBetween, ScenarioBetweenIn, ScenarioInRows, ScenarioOrder, ScenarioWrite, ScenarioSetupInsert }
type Scenario = {name: Str, budget_ms: Int, ratio_budget: Int, rounds: Int, kind: ScenarioKind, queries: List[QueryCase]}
type RunResult = {elapsed_ms: Int, comparisons: Int, mismatches: Int, reported: Int, ops: Int}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 100000, sort_rows: 1000000)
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
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "unclassified stream error"),
  }
}

proc parse_one(sql: Str) -> Result[ast.Parsed, failure.DbError] {
  let maybe = sql_parser.parse_next(sql, limits())?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "empty statement"))
  }
  Ok(maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""))
}

proc exec_one(connection: conn.Connection, sql: Str) -> Result[conn.Connection, failure.DbError] {
  let parsed = parse_one(sql)?
  let called = engine.execute(connection, parsed, [])?
  var count = 0
  let attempt = try {
    for row in called.cursor.rows { count += row.len() }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(called.connection),
    Err(error) => Err(to_db_error(error)),
  }
}

proc query_native(connection: conn.Connection, sql: Str) -> Result[List[List[value.Value]], failure.DbError] {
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

pure show_row(row: List[value.Value]) -> Str {
  var parts: List[Str] = []
  for item in row { parts += [show_value(item)] }
  parts.join("|")
}

pure show_rows(rows: List[List[value.Value]], ordered: Bool) -> Str {
  var lines: List[Str] = []
  for row in rows { lines += [show_row(row)] }
  if ordered {
    lines.join("\n")
  } else {
    let sorted = lines |> sort()
    sorted.join("\n")
  }
}

proc now_ns() -> Int {
  time.monotonic() ?? 0
}

pure calibration_loop(rounds: Int) -> Int {
  var acc = 1
  var index = 0
  while index < rounds {
    acc = (acc * 1103515245 + 12345) % 2147483648
    index += 1
  }
  acc
}

proc calibration_ms() -> Int {
  let started = now_ns()
  let _ = calibration_loop(500000)
  let elapsed = (now_ns() - started) / 1000000
  if elapsed < 1 { 1 } else { elapsed }
}

proc scenario_setup(kind: ScenarioKind) -> List[Str] {
  if kind == ScenarioSelect1 {
    var statements: List[Str] = ["CREATE TABLE t1(a INTEGER, b INTEGER, c INTEGER, d INTEGER, e INTEGER)"]
    var rows: List[List[Int]] = [
      [104, 100, 102, 101, 103], [107, 105, 106, 108, 109], [110, 113, 114, 112, 111],
      [116, 118, 119, 117, 115], [123, 121, 122, 124, 120], [127, 125, 128, 129, 126],
      [132, 130, 134, 131, 133], [138, 137, 136, 139, 135], [144, 143, 141, 140, 142],
      [145, 147, 149, 146, 148], [151, 152, 150, 153, 154], [155, 158, 157, 159, 156],
      [161, 162, 160, 163, 164], [167, 166, 169, 168, 165], [171, 174, 170, 172, 173],
      [177, 175, 176, 179, 178], [181, 184, 180, 182, 183], [187, 185, 188, 186, 189],
      [190, 191, 194, 193, 192], [195, 198, 197, 199, 196], [200, 202, 201, 204, 203],
      [207, 205, 208, 206, 209], [213, 211, 214, 210, 212], [219, 216, 218, 217, 215],
      [220, 224, 222, 221, 223], [225, 228, 229, 227, 226], [231, 230, 233, 234, 232],
      [236, 239, 235, 237, 238], [242, 241, 240, 243, 244], [247, 245, 249, 246, 248]
    ]
    var batch: List[Str] = []
    for row in rows {
      batch += [f"({row[0]},{row[1]},{row[2]},{row[3]},{row[4]})"]
    }
    statements += ["INSERT INTO t1 VALUES" + batch.join(",")]
    return statements
  }
  if kind == ScenarioIndex {
    var statements: List[Str] = ["CREATE TABLE tab0(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)"]
    var seed = 12345
    var index = 0
    var batch: List[Str] = []
    while index < 60 {
      seed = (seed * 1103515245 + 12345) % 2147483648
      let col0 = (index * 17 + 5) % 1000
      let col3 = (index * 31 + 7) % 1000
      var col1 = f"{index % 100}.{seed % 1000}"
      if index == 5 { col1 = "5.0" }
      let col2 = f"t{index}"
      seed = (seed * 1103515245 + 12345) % 2147483648
      let col4 = f"{(index * 7) % 100}.{seed % 1000}"
      let col5 = f"s{index % 23}"
      if index % 37 == 0 {
        batch += [f"({index},{col0},NULL,'{col2}',NULL,{col4},'{col5}')"]
      } else {
        batch += [f"({index},{col0},{col1},'{col2}',{col3},{col4},'{col5}')"]
      }
      index += 1
    }
    statements += ["INSERT INTO tab0 VALUES" + batch.join(",")]
    statements += [
      "CREATE INDEX idx_tab0_0 ON tab0 (col0)",
      "CREATE INDEX idx_tab0_1 ON tab0 (col1)",
      "CREATE INDEX idx_tab0_3 ON tab0 (col3)",
      "CREATE TABLE tab1(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
      "INSERT INTO tab1 SELECT * FROM tab0",
      "CREATE INDEX idx_tab1_0 ON tab1 (col0)"
    ]
    return statements
  }
  if kind == ScenarioJoin {
    var statements: List[Str] = []
    var t = 0
    while t < 4 {
      statements += [f"CREATE TABLE tj{t}(a{t} INTEGER PRIMARY KEY, b{t} INTEGER, x{t} TEXT)"]
      var row = 1
      var batch: List[Str] = []
      while row <= 12 {
        let b = (row * 7 + t * 3) % 12 + 1
        batch += [f"({row},{b},'r{row}')"]
        row += 1
      }
      statements += [f"INSERT INTO tj{t} VALUES" + batch.join(",")]
      t += 1
    }
    return statements
  }
  if kind == ScenarioCorrelated {
    let statements: List[Str] = ["CREATE TABLE t1(a INTEGER, b INTEGER, c INTEGER, d INTEGER, e INTEGER)"]
    var rows: List[Str] = []
    var index = 0
    while index < 100 {
      let a = (index * 17 + 3) % 100
      let b = (index * 23 + 7) % 100
      let c = (index * 31 + 11) % 100
      let d = (index * 41 + 5) % 100
      let e = (index * 53 + 19) % 100
      rows += [f"({a},{b},{c},{d},{e})"]
      index += 1
    }
    return statements + ["INSERT INTO t1 VALUES" + rows.join(",")]
  }
  if kind == ScenarioHash {
    let statements: List[Str] = ["CREATE TABLE g(id INTEGER PRIMARY KEY, k INTEGER, v INTEGER, t TEXT COLLATE NOCASE, r TEXT COLLATE RTRIM)"]
    var rows: List[Str] = []
    var index = 0
    while index < 1000 {
      let k = (index * 13) % 37
      let v = (index * 29) % 211
      let raw = if index % 2 == 0 { "V" } else { "v" }
      let text = raw + f"{index % 41}"
      let trimmed = "r" + f"{index % 23}"
      let pad = if index % 3 == 0 { "  " } else { "" }
      rows += [f"({index + 1},{k},{v},'{text}','{trimmed}{pad}')"]
      index += 1
    }
    return statements + ["INSERT INTO g VALUES" + rows.join(",")]
  }
  if kind == ScenarioBetween or kind == ScenarioBetweenIn or kind == ScenarioOrder {
    var statements: List[Str] = ["CREATE TABLE tab0(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)"]
    var seed = 12345
    var index = 0
    var batch: List[Str] = []
    while index < 100 {
      seed = (seed * 1103515245 + 12345) % 2147483648
      let col0 = (index * 17 + 5) % 1000
      let col3 = (index * 31 + 7) % 1000
      let col1 = f"{index % 100}.{(seed % 999) + 1}"
      let col2 = f"t{index}"
      seed = (seed * 1103515245 + 12345) % 2147483648
      let col4 = f"{(index * 7) % 100}.{(seed % 999) + 1}"
      let col5 = f"s{index % 23}"
      if index % 37 == 0 {
        batch += [f"({index},{col0},NULL,'{col2}',NULL,{col4},'{col5}')"]
      } else {
        batch += [f"({index},{col0},{col1},'{col2}',{col3},{col4},'{col5}')"]
      }
      index += 1
    }
    return statements + ["INSERT INTO tab0 VALUES" + batch.join(",")]
  }
  if kind == ScenarioInRows {
    var statements: List[Str] = ["CREATE TABLE tab0(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)"]
    var seed = 987654
    var index = 0
    var batch: List[Str] = []
    while index < 1000 {
      seed = (seed * 1103515245 + 12345) % 2147483648
      let col0 = (index * 17 + 5) % 10000
      let col3 = (index * 31 + 7) % 10000
      let col1 = f"{index % 100}.{(seed % 999) + 1}"
      let col2 = f"t{index}"
      seed = (seed * 1103515245 + 12345) % 2147483648
      let col4 = f"{(index * 7) % 100}.{(seed % 9999) + 1}"
      let col5 = f"s{index % 23}"
      if index % 37 == 0 {
        batch += [f"({index},{col0},NULL,'{col2}',NULL,{col4},'{col5}')"]
      } else {
        batch += [f"({index},{col0},{col1},'{col2}',{col3},{col4},'{col5}')"]
      }
      index += 1
    }
    return statements + ["INSERT INTO tab0 VALUES" + batch.join(",")]
  }
  if kind == ScenarioWrite {
    return write_setup_statements()
  }
  var statements: List[Str] = [
    "CREATE TABLE tab0(col0 INTEGER, col1 INTEGER, col2 INTEGER)",
    "CREATE TABLE tab1(col0 INTEGER, col1 INTEGER, col2 INTEGER)",
    "CREATE TABLE tab2(col0 INTEGER, col1 INTEGER, col2 INTEGER)",
    "INSERT INTO tab0 VALUES(89,91,82),(35,97,1),(24,86,33)",
    "INSERT INTO tab1 VALUES(64,10,57),(3,26,54),(80,13,96)",
    "INSERT INTO tab2 VALUES(7,31,27),(79,17,38),(78,59,26)"
  ]
  statements
}

pure q(sql: Str, ordered: Bool) -> QueryCase {
  QueryCase(sql: sql, ordered: ordered)
}

proc scenario_queries(kind: ScenarioKind) -> List[QueryCase] {
  if kind == ScenarioSelect1 {
    return [
      q("SELECT b, c, a-b, d-e, a+b*2+c*3+d*4 FROM t1 WHERE d>e OR c BETWEEN b-2 AND d+2 ORDER BY 2,1,4,3,5", true),
      q("SELECT a-b, CASE WHEN a<b-3 THEN 111 WHEN a<=b THEN 222 WHEN a<b+3 THEN 333 ELSE 444 END FROM t1 WHERE c BETWEEN b-2 AND d+2 AND b>c AND (a>b-2 AND a<b+2) ORDER BY 1,2", true),
      q("SELECT b, abs(a), a, c FROM t1 WHERE c BETWEEN b-2 AND d+2 OR (e>c OR e<d) OR b>c ORDER BY 4,3,2,1", true),
      q("SELECT a+b*2+c*3+d*4, (SELECT count(*) FROM t1 AS x WHERE x.b<t1.b), c-d, a+b*2 FROM t1 WHERE EXISTS(SELECT 1 FROM t1 AS x WHERE x.b<t1.b) AND b>c ORDER BY 2,4,3,1", true),
      q("SELECT b, abs(b-c) FROM t1 WHERE c>d AND a>b AND EXISTS(SELECT 1 FROM t1 AS x WHERE x.b<t1.b) ORDER BY 2,1", true),
      q("SELECT CASE WHEN a<b-3 THEN 111 WHEN a<=b THEN 222 WHEN a<b+3 THEN 333 ELSE 444 END, d-e, b, (SELECT count(*) FROM t1 AS x WHERE x.c>t1.c AND x.d<t1.d), a-b, a, e FROM t1 ORDER BY 4,5,1,3,7,6,2", true),
      q("SELECT d, CASE WHEN c>(SELECT avg(c) FROM t1) THEN a*2 ELSE b*10 END, abs(b-c), a+b*2+c*3+d*4+e*5 FROM t1 ORDER BY 1,2,3,4", true),
      q("SELECT a+b*2+c*3, (a+b+c+d+e)/5, a, c FROM t1 WHERE c BETWEEN b-2 AND d+2 AND b>c ORDER BY 1,2,3,4", true),
      q("SELECT b, c, (a+b+c+d+e)/5, CASE WHEN a<b-3 THEN 111 WHEN a<=b THEN 222 WHEN a<b+3 THEN 333 ELSE 444 END FROM t1 ORDER BY 4,3,2,1", true),
      q("SELECT a, b, c, d, e FROM t1 WHERE EXISTS(SELECT 1 FROM t1 AS x WHERE x.b<t1.b) OR c>d OR (a>b-2 AND a<b+2) ORDER BY 3,5,2,4,1", true)
    ]
  }
  if kind == ScenarioIndex {
    return [
      q("SELECT pk, col0 FROM tab0 WHERE col0 = 73 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 < 10 ORDER BY pk", true),
      q("SELECT pk, col0 FROM tab0 WHERE col0 BETWEEN 10 AND 60 ORDER BY pk", true),
      q("SELECT pk, col0 FROM tab0 WHERE pk >= 50 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE pk = 59", true),
      q("SELECT pk, col3 FROM tab0 WHERE col3 > 50 AND col0 < 100 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col1 < 5.5 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 IN (5, 22, 39, 999) ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 IN (SELECT col3 FROM tab1 WHERE col3 < 100) ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col3 IS NULL ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 = 5 AND col3 IS NULL ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 = -5 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 = '73' ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 = 'abc' ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col1 = 5 ORDER BY pk", true),
      q("SELECT col2, pk FROM tab0 WHERE col2 = 't10' ORDER BY pk", true),
      q("SELECT COUNT(*) FROM tab0", true),
      q("SELECT col3, COUNT(*) FROM tab0 GROUP BY col3 ORDER BY col3", true),
      q("SELECT DISTINCT col5 FROM tab0 ORDER BY col5", true),
      q("SELECT pk FROM tab1 WHERE col0 = 73 ORDER BY pk", true),
      q("SELECT a.pk FROM tab0 AS a WHERE EXISTS(SELECT 1 FROM tab1 AS b WHERE a.col0 = b.col0) ORDER BY a.pk", true),
      q("SELECT pk FROM tab0 AS a WHERE (SELECT COUNT(*) FROM tab1 AS b WHERE b.col0 = a.col0) > 1 ORDER BY pk", true),
      q("SELECT a.pk, b.pk FROM tab0 AS a JOIN tab1 AS b ON a.col0 = b.col0 WHERE a.col0 < 5 ORDER BY a.pk, b.pk", true),
      q("SELECT pk FROM tab0 WHERE col0 <= 20 ORDER BY pk DESC", true),
      q("SELECT col0, col3 FROM tab0 WHERE col3 >= 250 AND col3 < 260 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col1 BETWEEN 1.0 AND 2.0 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 > 990 OR col3 < 10 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE NOT (col0 = 5) AND col0 < 10 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 = 5 OR col0 = 22 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 >= 100 AND col0 <= 110 ORDER BY pk", true),
      q("SELECT pk FROM tab0 WHERE col0 BETWEEN 10 AND 60 AND col3 = 69 ORDER BY pk", true)
    ]
  }
  if kind == ScenarioJoin {
    return [
      q("SELECT tj0.x0, tj1.x1, tj2.x2, tj3.x3 FROM tj0, tj1, tj2, tj3 WHERE a0 = b1 AND a1 = b2 AND a2 = b3 ORDER BY tj0.a0, tj3.a3", true),
      q("SELECT tj0.x0, tj1.x1, tj2.x2 FROM tj0, tj1, tj2 WHERE a0 = b1 AND a0 = 6 AND a0 = b2 ORDER BY tj0.a0, tj1.a1", true),
      q("SELECT tj0.x0, tj1.x1, tj2.x2, tj3.x3 FROM tj0, tj1, tj2, tj3 WHERE a0 = 6 AND a0 = b1 AND b0 = b2 AND b2 = b3 ORDER BY tj1.a1, tj3.a3", true),
      q("SELECT tj0.a0, tj1.a1 FROM tj0 LEFT JOIN tj1 ON tj0.a0 = tj1.b1 WHERE tj0.a0 < 5 ORDER BY tj0.a0, tj1.a1", true),
      q("SELECT tj0.a0, tj1.a1 FROM tj0 LEFT JOIN tj1 ON tj0.a0 = tj1.b1 AND tj1.a1 = 3 WHERE tj0.a0 < 5 ORDER BY tj0.a0, tj1.a1", true),
      q("SELECT tj0.a0, tj1.a1 FROM tj0 LEFT JOIN tj1 ON tj0.a0 = tj1.b1 WHERE tj1.a1 IS NULL ORDER BY tj0.a0", true)
    ]
  }
  if kind == ScenarioCorrelated {
    return [
      q("SELECT a, (SELECT count(*) FROM t1 AS x WHERE x.b < t1.b) FROM t1 WHERE c > 10 ORDER BY a", true),
      q("SELECT b FROM t1 WHERE EXISTS(SELECT 1 FROM t1 AS x WHERE x.b = t1.b + 5) ORDER BY b", true),
      q("SELECT a, (SELECT max(c) FROM t1 AS x WHERE x.d < t1.d) FROM t1 WHERE a < 30 ORDER BY a", true),
      q("SELECT a FROM t1 WHERE (SELECT count(*) FROM t1 AS x WHERE x.c > t1.c AND x.d < t1.d) > 3 ORDER BY a", true)
    ]
  }
  if kind == ScenarioHash {
    return [
      q("SELECT DISTINCT k FROM g ORDER BY k", true),
      q("SELECT k, COUNT(*) FROM g GROUP BY k ORDER BY k", true),
      q("SELECT DISTINCT v FROM g ORDER BY v", true),
      q("SELECT t, COUNT(*) FROM g GROUP BY t ORDER BY t", true),
      q("SELECT COUNT(*) FROM (SELECT DISTINCT id FROM g)", true),
      q("SELECT id FROM g WHERE k IN (1, 5, 9, 13, 17) ORDER BY id", true),
      q("SELECT DISTINCT r FROM g ORDER BY r", true)
    ]
  }
  if kind == ScenarioBetweenIn {
    return [
      q("SELECT pk FROM tab0 WHERE (((col4 > 936.46 OR col0 < 852 OR (col0 > 117) AND col4 IS NULL OR col4 < 169.46 OR col4 <= 97.89 AND col0 >= 879 OR (col1 = 65.1 OR col1 = 135.71 AND col3 > 100) AND (col0 BETWEEN 192 AND 526) OR col3 <= 958 AND col1 >= 350.82 OR (col3 <= 673) AND col4 IS NULL OR col1 <= 236.66 OR (col3 <= 843 AND (col0 > 251 AND (col0 >= 570 AND col3 >= 254))) OR col1 >= 451.92 AND col3 > 754) AND (col1 IN (SELECT col4 FROM tab0 WHERE col0 < 62))) OR (col0 = 525 AND col4 >= 379.19 AND col1 < 550.62 AND col3 >= 259 AND col0 > 408))", false),
      q("SELECT pk FROM tab0 WHERE ((col4 > 936.46 OR col0 < 852 OR (col0 > 117) AND col4 IS NULL OR col4 < 169.46) AND col1 IN (SELECT col4 FROM tab0 WHERE col0 < 62)) OR col3 = 525", false),
      q("SELECT pk FROM tab0 WHERE col1 NOT IN (SELECT col4 FROM tab0 WHERE col0 < 62) AND col0 < 300", false)
    ]
  }
  if kind == ScenarioBetween {
    return [
      q("SELECT pk FROM tab0 WHERE ((((col1 = 118.65 AND (col3 IS NULL) OR col1 IS NULL OR (((col0 IS NULL)))) OR col3 BETWEEN 228 AND 238 AND col0 > 466 AND (col3 < 723) OR col3 < 165 AND ((col3 < 218) OR col1 IS NULL) OR col0 > 75 AND col3 = 842 OR col0 >= 188 AND col3 IS NULL OR col0 >= 241 OR col4 > 820.75 AND (col1 >= 662.44)))) OR (col3 = 711) OR col1 >= 57.85 OR col3 IN (104,735)", false),
      q("SELECT pk FROM tab0 WHERE ((((col1 = 118.65 AND (col3 IS NULL) OR col1 IS NULL OR (((col0 IS NULL)))) OR (col3 >= 228 AND col3 <= 238) AND col0 > 466 AND (col3 < 723) OR col3 < 165 AND ((col3 < 218) OR col1 IS NULL) OR col0 > 75 AND col3 = 842 OR col0 >= 188 AND col3 IS NULL OR col0 >= 241 OR col4 > 820.75 AND (col1 >= 662.44)))) OR (col3 = 711) OR col1 >= 57.85 OR col3 IN (104,735)", false),
      q("SELECT pk FROM tab0 WHERE (((col3 >= 584 AND (col3 < 734)) OR col3 IS NULL) OR ((col3 < 928 AND (((col3 < 260 AND col3 < 629) OR (col4 > 237.90 AND col3 BETWEEN 1 AND 300))) AND col0 >= 10)) OR col3 IN (1, 2, 3) OR col1 IS NULL)", false)
    ]
  }
  if kind == ScenarioInRows {
    return [
      q("SELECT pk FROM tab0 WHERE ((col0 > 3798) AND ((((((col0 >= 9889)))) AND (col0 > 8794 AND col1 = 3278.82 AND (((((col0 IS NULL))))) AND col0 > 5075 AND (((col0 > 7302 AND col0 > 4752 AND (col3 > 878 OR col3 IN (5848,4289,6028,5005)) AND col0 > 9523) AND (col3 <= 7845) AND col4 IS NULL AND col0 > 840 AND col0 > 5764))) AND col3 < 6282 AND (((col4 IS NULL OR col3 > 8958 AND col0 < 3212) AND (col0 <= 5000 OR col3 BETWEEN 100 AND 2000)))))) OR col3 = 711 OR col1 >= 57.85 OR col3 IN (104,735,9,20,40)", false),
      q("SELECT pk FROM tab0 WHERE (((col1 = 118.65 AND (col3 IS NULL)) OR col1 IS NULL OR ((col0 IS NULL))) OR col3 BETWEEN 228 AND 238 AND col0 > 466 AND (col3 < 723) OR col3 < 165 AND ((col3 < 218) OR col1 IS NULL) OR col0 > 75 AND col3 = 842 OR col0 >= 188 AND col3 IS NULL OR col0 >= 241 OR col4 > 820.75 AND (col1 >= 662.44)) OR (col3 = 711) OR col1 >= 57.85 OR col3 IN (104,735)", false),
      q("SELECT pk FROM tab0 WHERE (((col3 >= 584 AND (col3 < 734)) OR col3 IS NULL) OR ((col3 < 928 AND (((col3 < 260 AND col3 < 629) OR (col4 > 237.90 AND col3 BETWEEN 1 AND 300))) AND col0 >= 10)) OR col3 IN (1, 2, 3) OR col1 IS NULL OR col4 IN (10.5, 200.25, 300.75, 400.5) OR col2 IS NULL)", false)
    ]
  }
  if kind == ScenarioOrder {
    return [
      q("SELECT pk FROM tab0 WHERE col1 <= 857.86 ORDER BY 1 DESC", true),
      q("SELECT pk FROM tab0 WHERE col1 <= 857.86 ORDER BY 1", true),
      q("SELECT pk FROM tab0 WHERE col3 < 500 OR col1 > 50 ORDER BY pk DESC", true),
      q("SELECT pk FROM tab0 WHERE col0 > 37 ORDER BY 1 DESC LIMIT 20 OFFSET 3", true),
      q("SELECT DISTINCT col5 FROM tab0 ORDER BY col5 DESC", true)
    ]
  }
  return [
    q("SELECT ALL * FROM tab0 cor0 CROSS JOIN tab2 AS cor1 ORDER BY 1,2,3,4,5,6", false),
    q("SELECT DISTINCT * FROM tab2, tab2 cor0 ORDER BY 1,2,3,4,5,6", false),
    q("SELECT * FROM tab1, tab2 cor0 ORDER BY 1,2,3,4,5,6", false),
    q("SELECT * FROM tab0, tab0 AS cor0 ORDER BY 1,2,3,4,5,6", false),
    q("SELECT DISTINCT * FROM tab1 AS cor0 ORDER BY 1,2,3", false),
    q("SELECT col0, col1 FROM tab0 WHERE col0 > 20 OR col1 < 90 ORDER BY col0, col1", true),
    q("SELECT COUNT(*) FROM tab0 WHERE col1 BETWEEN 80 AND 100", true),
    q("SELECT col0, COUNT(*) FROM tab0 GROUP BY col0 ORDER BY col0", true),
    q("SELECT col0 FROM tab0 WHERE col0 IN (24, 35, 999) ORDER BY col0", true),
    q("SELECT col0 FROM tab0 WHERE col0 IS NOT NULL AND col2 > 30 ORDER BY col0", true),
    q("SELECT col0 + col1 * 2, col2 - 1 FROM tab0 ORDER BY 1, 2", true),
    q("SELECT CASE WHEN col0 > 30 THEN 1 ELSE 0 END, col1 FROM tab0 ORDER BY 2, 1", true),
    q("SELECT col0 FROM tab0 WHERE NOT (col0 = 89) ORDER BY col0", true),
    q("SELECT col0 FROM tab0 WHERE col1 > 50 AND (col2 < 60 OR col0 >= 80) ORDER BY col0", true),
    q("SELECT a.col0, b.col1 FROM tab0 AS a, tab1 AS b WHERE a.col0 = b.col0 ORDER BY a.col0, b.col1", false),
    q("SELECT MAX(col0), MIN(col1), SUM(col2) FROM tab0", true),
    q("SELECT col0, col1 FROM tab0 LIMIT 2", true),
    q("SELECT DISTINCT col1 FROM tab0 ORDER BY col1", true),
    q("SELECT col0 FROM tab0 WHERE col0 <> 24 ORDER BY col0", true),
    q("SELECT col2 FROM tab1 ORDER BY col2 DESC", true)
  ]
}

proc outcomes_match(left: List[List[value.Value]], right: List[List[value.Value]], ordered: Bool) -> Bool {
  if left.len() != right.len() { return false }
  var left_rows: List[Str] = []
  var right_rows: List[Str] = []
  for row in left { left_rows += [show_row(row)] }
  for row in right { right_rows += [show_row(row)] }
  if ordered {
    var index = 0
    while index < left_rows.len() {
      if left_rows[index] != right_rows[index] { return false }
      index += 1
    }
    true
  } else {
    let sorted_left = left_rows |> sort()
    let sorted_right = right_rows |> sort()
    var index = 0
    while index < sorted_left.len() {
      if sorted_left[index] != sorted_right[index] { return false }
      index += 1
    }
    true
  }
}

proc run_scenario(scenario: Scenario, setup: List[Str], queries: List[QueryCase], rounds: Int) -> Result[RunResult] {
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  for statement in setup {
    connection = exec_one(connection, statement)?
  }
  let oracle = sqlite.memory()?
  for statement in setup {
    let _ = oracle.execute(statement)?
  }
  var expected_all: List[List[List[value.Value]]] = []
  for item in queries {
    let oracle_result = oracle.query(item.sql, [])?
    var expected: List[List[value.Value]] = []
    for row in oracle_result.rows {
      var values: List[value.Value] = []
      for cell in row { values += [cell_to_value(cell)] }
      expected += [values]
    }
    expected_all += [expected]
  }
  var elapsed_ms = -1
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  var round = 0
  while round < rounds {
    let started = now_ns()
    var native_all: List[List[List[value.Value]]] = []
    for item in queries {
      native_all += [query_native(connection, item.sql)?]
    }
    let round_ms = (now_ns() - started) / 1000000
    if elapsed_ms < 0 or round_ms < elapsed_ms { elapsed_ms = round_ms }
    var index = 0
    while index < queries.len() {
      let item = queries[index]
      let native = native_all[index]
      let expected = expected_all[index]
      comparisons += 1
      if !outcomes_match(native, expected, item.ordered) {
        mismatches += 1
        if reported < 8 {
          reported += 1
          eprint f"MISMATCH scenario={scenario.name} sql={item.sql}"
          eprint f"  native_rows={native.len()} oracle_rows={expected.len()}"
          print f"  native={show_rows(native, item.ordered)}"
          print f"  oracle={show_rows(expected, item.ordered)}"
        }
      }
      index += 1
    }
    round += 1
  }
  Ok(RunResult(elapsed_ms: elapsed_ms, comparisons: comparisons, mismatches: mismatches, reported: reported, ops: comparisons))
}

proc write_table_batch(count: Int, offset: Int) -> List[Str] {
  var batch: List[Str] = []
  var index = 0
  while index < count {
    let pk = index + offset
    let col0 = (index * 17 + 5) % 1000
    let col3 = (index * 31 + 7) % 1000
    let col1 = f"{index % 100}.{(index * 37 % 999) + 1}"
    let col4 = f"{(index * 7) % 100}.{(index * 53 % 999) + 1}"
    batch += [f"({pk},{col0},{col1},'t{pk}',{col3},{col4},'s{index % 23}')"]
    index += 1
  }
  batch
}

proc write_setup_statements() -> List[Str] {
  var statements: List[Str] = ["CREATE TABLE tab0(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)"]
  statements += ["INSERT INTO tab0 VALUES" + write_table_batch(100, 0).join(",")]
  var t = 1
  while t <= 2 {
    statements += [f"CREATE TABLE tab{t}(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)"]
    statements += [f"CREATE INDEX idx_tab{t}_0 ON tab{t} (col0)"]
    statements += [f"CREATE INDEX idx_tab{t}_1 ON tab{t} (col1)"]
    statements += [f"CREATE INDEX idx_tab{t}_3 ON tab{t} (col3)"]
    statements += [f"CREATE INDEX idx_tab{t}_4 ON tab{t} (col4)"]
    t += 1
  }
  statements
}

proc write_bench_sqls() -> List[Str] {
  var statements: List[Str] = []
  let batch = write_table_batch(60, 1000)
  var index = 0
  while index < batch.len() {
    statements += ["INSERT INTO tab1 VALUES" + batch[index]]
    index += 1
  }
  statements += ["INSERT INTO tab2 SELECT * FROM tab0"]
  statements
}

proc setup_insert_statements() -> List[Str] {
  var statements: List[Str] = ["CREATE TABLE tab0(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)"]
  statements += ["INSERT INTO tab0 VALUES" + write_table_batch(100, 0).join(",")]
  statements += [
    "CREATE TABLE tab1(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab1_0 ON tab1 (col0)",
    "CREATE INDEX idx_tab1_1 ON tab1 (col1)",
    "CREATE INDEX idx_tab1_3 ON tab1 (col3)",
    "CREATE INDEX idx_tab1_4 ON tab1 (col4)",
    "CREATE TABLE tab2(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE UNIQUE INDEX idx_tab2_0 ON tab2 (col1 DESC,col4 DESC)",
    "CREATE INDEX idx_tab2_1 ON tab2 (col1,col0)",
    "CREATE INDEX idx_tab2_2 ON tab2 (col4,col0)",
    "CREATE INDEX idx_tab2_3 ON tab2 (col3 DESC)",
    "CREATE TABLE tab3(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE INDEX idx_tab3_0 ON tab3 (col0,col3 DESC)",
    "CREATE UNIQUE INDEX idx_tab3_1 ON tab3 (col1 DESC,col4 DESC)",
    "CREATE UNIQUE INDEX idx_tab3_3 ON tab3 (col0 DESC,col1,col3)",
    "CREATE UNIQUE INDEX idx_tab3_4 ON tab3 (col4)",
    "CREATE TABLE tab4(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
    "CREATE UNIQUE INDEX idx_tab4_0 ON tab4 (col3 DESC,col1)",
    "CREATE UNIQUE INDEX idx_tab4_1 ON tab4 (col1)"
  ]
  statements
}

pure setup_insert_writes() -> List[Str] {
  [
    "INSERT INTO tab1 SELECT * FROM tab0",
    "INSERT INTO tab2 SELECT * FROM tab0",
    "INSERT INTO tab3 SELECT * FROM tab0",
    "INSERT INTO tab4 SELECT * FROM tab0"
  ]
}

proc run_setup_insert_scenario(rounds: Int) -> Result[RunResult] {
  var elapsed_ms = -1
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  var ops = 0
  let writes = setup_insert_writes()
  var round = 0
  while round < rounds {
    let setup = setup_insert_statements()
    var connection = engine.open_memory(conn.OpenCreate, limits())?
    for statement in setup {
      connection = exec_one(connection, statement)?
    }
    let oracle = sqlite.memory()?
    for statement in setup {
      let _ = oracle.execute(statement)?
    }
    let started = now_ns()
    for statement in writes {
      connection = exec_one(connection, statement)?
    }
    let round_ms = (now_ns() - started) / 1000000
    if elapsed_ms < 0 or round_ms < elapsed_ms { elapsed_ms = round_ms }
    ops = writes.len()
    for statement in writes {
      let _ = oracle.execute(statement)?
    }
    for name in ["tab1", "tab2", "tab3", "tab4"] {
      let sql = f"SELECT COUNT(*), SUM(col0), SUM(col3), SUM(pk) FROM {name}"
      let native_rows = query_native(connection, sql)?
      let oracle_result = oracle.query(sql, [])?
      var expected: List[List[value.Value]] = []
      for row in oracle_result.rows {
        var values: List[value.Value] = []
        for cell in row { values += [cell_to_value(cell)] }
        expected += [values]
      }
      comparisons += 1
      if !outcomes_match(native_rows, expected, true) {
        mismatches += 1
        if reported < 4 {
          reported += 1
          eprint f"MISMATCH setup_insert sql={sql}"
        }
      }
      let probe = f"SELECT COUNT(*) FROM {name} WHERE col0 = 73 AND col3 < 1000"
      let probe_native = query_native(connection, probe)?
      let probe_oracle = oracle.query(probe, [])?
      var probe_expected: List[List[value.Value]] = []
      for row in probe_oracle.rows {
        var values: List[value.Value] = []
        for cell in row { values += [cell_to_value(cell)] }
        probe_expected += [values]
      }
      comparisons += 1
      if !outcomes_match(probe_native, probe_expected, true) {
        mismatches += 1
        if reported < 4 {
          reported += 1
          eprint f"MISMATCH setup_insert probe sql={probe}"
        }
      }
    }
    round += 1
  }
  Ok(RunResult(elapsed_ms: elapsed_ms, comparisons: comparisons, mismatches: mismatches, reported: reported, ops: ops))
}

proc run_write_scenario(rounds: Int) -> Result[RunResult] {
  var elapsed_ms = -1
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  var ops = 0
  let writes = write_bench_sqls()
  let checks = ["SELECT COUNT(*), SUM(col0), SUM(col3) FROM tab1", "SELECT COUNT(*), SUM(col0), SUM(col3) FROM tab2"]
  var round = 0
  while round < rounds {
    let setup = write_setup_statements()
    var connection = engine.open_memory(conn.OpenCreate, limits())?
    for statement in setup {
      connection = exec_one(connection, statement)?
    }
    let oracle = sqlite.memory()?
    for statement in setup {
      let _ = oracle.execute(statement)?
    }
    let started = now_ns()
    for statement in writes {
      connection = exec_one(connection, statement)?
    }
    let round_ms = (now_ns() - started) / 1000000
    if elapsed_ms < 0 or round_ms < elapsed_ms { elapsed_ms = round_ms }
    ops = writes.len()
    for statement in writes {
      let _ = oracle.execute(statement)?
    }
    for sql in checks {
      let native_rows = query_native(connection, sql)?
      let oracle_result = oracle.query(sql, [])?
      var expected: List[List[value.Value]] = []
      for row in oracle_result.rows {
        var values: List[value.Value] = []
        for cell in row { values += [cell_to_value(cell)] }
        expected += [values]
      }
      comparisons += 1
      if !outcomes_match(native_rows, expected, true) {
        mismatches += 1
        if reported < 4 {
          reported += 1
          eprint f"MISMATCH write sql={sql}"
        }
      }
    }
    round += 1
  }
  Ok(RunResult(elapsed_ms: elapsed_ms, comparisons: comparisons, mismatches: mismatches, reported: reported, ops: ops))
}

proc parse_scenario_kind(text: Str) -> Result[ScenarioKind, Str] {
  if text == "select1" { return Ok(ScenarioSelect1) }
  if text == "index" { return Ok(ScenarioIndex) }
  if text == "join" { return Ok(ScenarioJoin) }
  if text == "correlated" { return Ok(ScenarioCorrelated) }
  if text == "hash" { return Ok(ScenarioHash) }
  if text == "random" { return Ok(ScenarioRandom) }
  if text == "between" { return Ok(ScenarioBetween) }
  if text == "betweenin" { return Ok(ScenarioBetweenIn) }
  if text == "setupinsert" { return Ok(ScenarioSetupInsert) }
  if text == "inrows" { return Ok(ScenarioInRows) }
  if text == "order" { return Ok(ScenarioOrder) }
  if text == "write" { return Ok(ScenarioWrite) }
  Err("profile: unknown scenario kind: " + text)
}

proc main() {
  var selector: ScenarioKind? = null
  var rounds: Int? = null
  var index = 0
  while index < args.len() {
    if args[index] == "--rounds" and index + 1 < args.len() {
      let parsed_rounds = args[index + 1].parse_int() ?? 3
      rounds = if parsed_rounds < 1 { 1 } else { parsed_rounds }
      index += 2
    } else if args[index] == "--kind" and index + 1 < args.len() {
      let parsed_kind = parse_scenario_kind(args[index + 1])
      match parsed_kind {
        Ok(kind) => { selector = kind },
        Err(message) => {
          eprint $message
          exit 2
        },
      }
      index += 2
    } else {
      eprint f"profile: unknown argument: {args[index]}"
      exit 2
    }
  }
  let scenarios = [
    Scenario(name: "select1_30", budget_ms: 15000, ratio_budget: 25, rounds: 3, kind: ScenarioSelect1, queries: []),
    Scenario(name: "index_60", budget_ms: 45000, ratio_budget: 60, rounds: 3, kind: ScenarioIndex, queries: []),
    Scenario(name: "join_12x4", budget_ms: 15000, ratio_budget: 20, rounds: 3, kind: ScenarioJoin, queries: []),
    Scenario(name: "correlated_100", budget_ms: 20000, ratio_budget: 30, rounds: 3, kind: ScenarioCorrelated, queries: []),
    Scenario(name: "hash_1000", budget_ms: 12000, ratio_budget: 80, rounds: 3, kind: ScenarioHash, queries: []),
    Scenario(name: "random_small", budget_ms: 5000, ratio_budget: 20, rounds: 3, kind: ScenarioRandom, queries: []),
    Scenario(name: "between_100", budget_ms: 30000, ratio_budget: 50, rounds: 2, kind: ScenarioBetween, queries: []),
    Scenario(name: "between_in_100", budget_ms: 15000, ratio_budget: 20, rounds: 2, kind: ScenarioBetweenIn, queries: []),
    Scenario(name: "setup_insert_100", budget_ms: 30000, ratio_budget: 60, rounds: 1, kind: ScenarioSetupInsert, queries: []),
    Scenario(name: "in_rows_1000", budget_ms: 60000, ratio_budget: 90, rounds: 1, kind: ScenarioInRows, queries: []),
    Scenario(name: "order_100", budget_ms: 30000, ratio_budget: 50, rounds: 2, kind: ScenarioOrder, queries: []),
    Scenario(name: "write_160", budget_ms: 120000, ratio_budget: 120, rounds: 1, kind: ScenarioWrite, queries: [])
  ]
  let nominal_calibration_ms = 300
  let calib_ms = calibration_ms()
  print f"profile calibration_ms={calib_ms} nominal_calibration_ms={nominal_calibration_ms} calibration_rounds=500000"
  var failed = 0
  var total_ms = 0
  for scenario in scenarios {
    let chosen = selector
    if chosen != null and scenario.kind != (chosen ?? ScenarioSelect1) { continue }
    let effective_rounds = rounds ?? scenario.rounds
    let attempt = if scenario.kind == ScenarioWrite {
      eprint f"scenario {scenario.name} start ops={write_bench_sqls().len()}"
      run_write_scenario(effective_rounds)
    } else if scenario.kind == ScenarioSetupInsert {
      eprint f"scenario {scenario.name} start ops={setup_insert_writes().len()}"
      run_setup_insert_scenario(effective_rounds)
    } else {
      let setup = scenario_setup(scenario.kind)
      let queries = scenario_queries(scenario.kind)
      eprint f"scenario {scenario.name} start queries={queries.len()}"
      run_scenario(scenario, setup, queries, effective_rounds)
    }
    let after_calib = calibration_ms()
    let scenario_calib = if after_calib > calib_ms { after_calib } else { calib_ms }
    match attempt {
      Ok(result) => {
        total_ms += result.elapsed_ms
        let ratio = result.elapsed_ms / scenario_calib
        let ratio_ok = result.elapsed_ms <= scenario.ratio_budget * scenario_calib
        let budget_ms = if scenario_calib > nominal_calibration_ms {
          scenario.budget_ms * scenario_calib / nominal_calibration_ms
        } else {
          scenario.budget_ms
        }
        let budget_ok = result.elapsed_ms <= budget_ms
        let clean = result.mismatches == 0
        let status = if ratio_ok and budget_ok and clean { "PASS" } else { "FAIL" }
        if status != "PASS" { failed += 1 }
        print f"scenario {scenario.name} queries={result.comparisons} ops={result.ops} mismatches={result.mismatches} elapsed_ms={result.elapsed_ms} ratio={ratio} ratio_budget={scenario.ratio_budget} budget_ms={budget_ms} nominal_budget_ms={scenario.budget_ms} calibration_ms={scenario_calib} status={status}"
      },
      Err(error) => {
        failed += 1
        match error {
          failure.DbError.Sql {message} => eprint f"scenario {scenario.name} SQL error: {message}",
          failure.DbError.Unsupported {message, ..} => eprint f"scenario {scenario.name} unsupported: {message}",
          failure.DbError.Mismatch {message} => eprint f"scenario {scenario.name} mismatch error: {message}",
          failure.DbError.ResourceLimit {message, ..} => eprint f"scenario {scenario.name} limit: {message}",
          else => eprint f"scenario {scenario.name} failed",
        }
      },
    }
  }
  print f"profile total_ms={total_ms} failed={failed}"
  if failed > 0 { exit 1 }
  exit 0
}

main()
