##! Reference comparison against SQLite 3.54.1 for CREATE TABLE AS SELECT and DROP TABLE foreign key semantics: stored sqlite_schema text, deduplicated column names and true/false renaming, stored column types from result affinity, copied rows with affinity conversion, IF NOT EXISTS skipping select evaluation, DROP TABLE foreign key actions and violations, plus materialized database integrity and query equality.

use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use src.storage.tree.source
use sqlite

type SqlCell = Union[Int, Float, Str, Bytes]?
type Stats = {scenarios: Int, comparisons: Int, disagreements: Int, reported: Int}
type Outcome = {ok: Bool, code: Int, message: Str}
type StepOut = {outcome: Outcome, connection: conn.Connection}
type Scenario = {name: Str, statements: List[Str], queries: List[Str], tables: List[Str]}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 100000, sort_rows: 10000)
}

pure zero_stats() -> Stats {
  Stats(scenarios: 0, comparisons: 0, disagreements: 0, reported: 0)
}

pure count_scenario(stats: Stats) -> Stats {
  Stats(scenarios: stats.scenarios + 1, comparisons: stats.comparisons, disagreements: stats.disagreements, reported: stats.reported)
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = stats_in
  stats.comparisons += 1
  if !ok {
    stats.disagreements += 1
    if stats.reported < 40 {
      stats.reported += 1
      print f"MISMATCH {label}: expected [{expected}] actual [{actual}]"
    }
  }
  stats
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note_bool(stats, label, expected == actual, expected, actual)
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note_bool(stats, label, expected == actual, f"{expected}", f"{actual}")
}

pure real_bits(real_value: Float) -> Bytes {
  bytes.pack_float(real_value, "binary64", "big") ?? b""
}

pure cell_key(cell: SqlCell) -> Str {
  let dynamic: Any = cell
  if dynamic == null {
    "n"
  } else if dynamic is Int {
    "i" + f"{dynamic}"
  } else if dynamic is Float {
    "r" + real_bits(dynamic).hex()
  } else if dynamic is Str {
    "t" + bytes.from_text(dynamic).hex()
  } else if dynamic is Bytes {
    "b" + dynamic.hex()
  } else {
    "?"
  }
}

pure value_key(item: value.Value) -> Str {
  match item {
    value.SqlNull => "n",
    value.SqlInt(number) => "i" + f"{number}",
    value.SqlReal(number) => "r" + real_bits(number).hex(),
    value.SqlText(data) => "t" + data.hex(),
    value.SqlBlob(data) => "b" + data.hex(),
  }
}

pure error_text(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Sql {message} => message,
    failure.DbError.Unsupported {feature, ..} => "unsupported: " + feature,
    failure.DbError.Constraint {message, ..} => message,
    failure.DbError.Mismatch {message} => message,
    failure.DbError.TooBig {message} => message,
    failure.DbError.Range {message} => message,
    failure.DbError.Misuse {message} => message,
    failure.DbError.Busy {message} => message,
    failure.DbError.BusyRecovery {message} => message,
    failure.DbError.BusySnapshot {message} => message,
    failure.DbError.Locked {message} => message,
    failure.DbError.ReadOnly {message} => message,
    failure.DbError.Interrupted {message} => message,
    failure.DbError.SchemaChanged {message} => message,
    failure.DbError.CantOpen {message} => message,
    failure.DbError.NotADatabase {message} => message,
    failure.DbError.Corrupt {message, ..} => message,
    failure.DbError.Full {message} => message,
    failure.DbError.Io {message, ..} => message,
    failure.DbError.ResourceLimit {message, ..} => message,
  }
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
    failure.DbError.Busy {message} => failure.DbError.Busy(message: message),
    failure.DbError.BusyRecovery {message} => failure.DbError.BusyRecovery(message: message),
    failure.DbError.BusySnapshot {message} => failure.DbError.BusySnapshot(message: message),
    failure.DbError.Locked {message} => failure.DbError.Locked(message: message),
    failure.DbError.ReadOnly {message} => failure.DbError.ReadOnly(message: message),
    failure.DbError.Interrupted {message} => failure.DbError.Interrupted(message: message),
    failure.DbError.SchemaChanged {message} => failure.DbError.SchemaChanged(message: message),
    failure.DbError.CantOpen {message} => failure.DbError.CantOpen(message: message),
    failure.DbError.NotADatabase {message} => failure.DbError.NotADatabase(message: message),
    failure.DbError.Corrupt {page, message} => failure.DbError.Corrupt(page: page, message: message),
    failure.DbError.Full {message} => failure.DbError.Full(message: message),
    failure.DbError.Io {operation, message} => failure.DbError.Io(operation: operation, message: message),
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "unclassified stream error"),
  }
}

pure oracle_error_code(message_in: Str) -> Int {
  let marker = "Error code "
  let at = message_in.find(marker)
  if at == null { return 0 }
  let rest = message_in.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let colon = rest.find(":")
  if colon == null { return 0 }
  rest.byte_slice(offset: 0, length: colon ?? 0).parse_int() ?? 0
}

pure oracle_error_message(message_in: Str) -> Str {
  let marker = "Error code "
  let at = message_in.find(marker)
  if at == null { return message_in }
  let rest = message_in.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let colon = rest.find(":")
  if colon == null { return rest }
  var tail = rest.byte_slice(offset: (colon ?? 0) + 1)
  if tail.starts_with(" ") { tail = tail.byte_slice(offset: 1) }
  let sep = tail.find(": ")
  if sep != null {
    tail = tail.byte_slice(offset: (sep ?? 0) + 2)
  }
  tail
}

pure empty_parsed() -> ast.Parsed {
  ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
}

proc parse_statement(sql_text: Str) -> Result[ast.Parsed] {
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null {
    return Err(failure.DbError.Misuse(message: "test statement is empty"))
  }
  Ok(maybe ?? empty_parsed())
}

proc oracle_execute(odb, sql_text: Str) -> Result[Outcome] {
  match odb.execute(sql_text) {
    Ok(_) => Ok(Outcome(ok: true, code: 0, message: "")),
    Err(error) => Ok(Outcome(ok: false, code: oracle_error_code(error.message), message: oracle_error_message(error.message))),
  }
}

proc native_statement(connection: conn.Connection, sql_text: Str) -> Result[StepOut] {
  let parsed = parse_statement(sql_text)?
  match engine.step(connection, parsed, []) {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause} => {
        let code = failure.result_code(cause).extended
        Ok(StepOut(outcome: Outcome(ok: false, code: code, message: error_text(cause)), connection: next))
      },
    },
    Ok(execution) => {
      let attempt = try {
        for row in execution.cursor.rows {
          let _ = row
        }
        Ok(())
      }
      match attempt {
        Ok(_) => Ok(StepOut(outcome: Outcome(ok: true, code: 0, message: ""), connection: execution.connection)),
        Err(error) => {
          let mapped = to_db_error(error)
          Ok(StepOut(outcome: Outcome(ok: false, code: failure.result_code(mapped).extended, message: error_text(mapped)), connection: connection))
        },
      }
    },
  }
}

proc materialize(snapshot, path: Path) -> Result[Unit] {
  var parts: List[Bytes] = []
  for number in range(1, snapshot.page_count + 1) {
    parts += [source.read_page(snapshot, number)?]
  }
  match path.write(bytes.concat(parts)) {
    Ok(_) => Ok(()),
    Err(error) => Err(failure.DbError.Io(operation: "write database", message: error.message)),
  }
}

proc query_keys(db, sql_text: Str) -> Result[List[List[Str]]] {
  let answer = db.query(sql_text, [])?
  var rows: List[List[Str]] = []
  for row in answer.rows {
    var cells: List[Str] = []
    for cell in row {
      cells += [cell_key(cell)]
    }
    rows += [cells]
  }
  Ok(rows)
}

pure rows_shown(rows: List[List[Str]]) -> Str {
  var parts: List[Str] = []
  var shown = 0
  for row in rows {
    if shown < 6 {
      parts += [row.join(",")]
      shown += 1
    }
  }
  f"{rows.len()} rows: " + parts.join(" ; ")
}

pure rows_equal(expected: List[List[Str]], actual: List[List[Str]]) -> Bool {
  if expected.len() != actual.len() { return false }
  var i = 0
  while i < expected.len() {
    if expected[i].len() != actual[i].len() { return false }
    var j = 0
    while j < expected[i].len() {
      if expected[i][j] != actual[i][j] { return false }
      j += 1
    }
    i += 1
  }
  true
}

proc safe_query_keys(db, sql_text: Str) -> List[List[Str]] {
  match db.query(sql_text, []) {
    Ok(answer) => {
      var rows: List[List[Str]] = []
      for row in answer.rows {
        var cells: List[Str] = []
        for cell in row {
          cells += [cell_key(cell)]
        }
        rows += [cells]
      }
      rows
    },
    Err(error) => {
      var row: List[Str] = ["<error>", oracle_error_message(error.message)]
      [row]
    },
  }
}

proc compare_query(stats: Stats, label: Str, odb, ndb, sql_text: Str) -> Result[Stats] {
  let left = safe_query_keys(odb, sql_text)
  let right = safe_query_keys(ndb, sql_text)
  let ok = rows_equal(left, right)
  Ok(note_bool(stats, label + " " + sql_text, ok, rows_shown(left), rows_shown(right)))
}

proc compare_engine_query(stats: Stats, label: Str, connection: conn.Connection, odb, sql_text: Str) -> Result[Stats] {
  let oracle_rows = safe_query_keys(odb, sql_text)
  let parsed = parse_statement(sql_text)?
  match engine.step(connection, parsed, []) {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: _next, cause} => {
        Ok(note_bool(stats, label + " native " + sql_text, false, rows_shown(oracle_rows), "error: " + error_text(cause)))
      },
    },
    Ok(execution) => {
      var rows: List[List[Str]] = []
      let attempt = try {
        for row in execution.cursor.rows {
          var cells: List[Str] = []
          for item in row {
            cells += [value_key(item)]
          }
          rows += [cells]
        }
        Ok(())
      }
      match attempt {
        Ok(_) => Ok(note_bool(stats, label + " native " + sql_text, rows_equal(oracle_rows, rows), rows_shown(oracle_rows), rows_shown(rows))),
        Err(error) => Ok(note_bool(stats, label + " native " + sql_text, false, rows_shown(oracle_rows), "stream error")),
      }
    },
  }
}

pure first_int(rows: List[List[Str]]) -> Int {
  if rows.len() == 0 { return 0 }
  if rows[0].len() == 0 { return 0 }
  let encoded = rows[0][0]
  if encoded.byte_len() < 2 { return 0 }
  if (encoded.byte_at(0) ?? 0) != 105 { return 0 }
  encoded.byte_slice(1).parse_int() ?? 0
}

pure schema_delta(start: List[List[Str]], end: List[List[Str]]) -> Int {
  first_int(end) - first_int(start)
}

pure schema_delta_from_cookie(start_cookie: Int, end: List[List[Str]]) -> Int {
  first_int(end) - start_cookie
}

proc run_scenario(dir: Path, scenario: Scenario, stats_in: Stats) -> Result[Stats] {
  var s = count_scenario(stats_in)
  let oracle_path = dir / (scenario.name + "_oracle.db")
  let native_path = dir / (scenario.name + "_native.db")
  let odb = sqlite.open(oracle_path)?
  let oracle_start = query_keys(odb, "PRAGMA schema_version")?
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  let native_start_cookie = connection.schema.cookie
  for sql_text in scenario.statements {
    let oracle_out = oracle_execute(odb, sql_text)?
    let native_out = native_statement(connection, sql_text)?
    connection = native_out.connection
    let label = scenario.name + " stmt [" + sql_text + "]"
    s = note_bool(s, label + " ok", oracle_out.ok == native_out.outcome.ok, f"{oracle_out.ok}", f"{native_out.outcome.ok}")
    if !oracle_out.ok or !native_out.outcome.ok {
      if !oracle_out.ok and !native_out.outcome.ok {
        s = check_int(s, label + " code", oracle_out.code, native_out.outcome.code)
        s = check_text(s, label + " message", oracle_out.message, native_out.outcome.message)
      }
    }
  }
  materialize(connection.snapshot, native_path)?
  let ndb = sqlite.open(native_path)?
  let oracle_check = odb.query("PRAGMA integrity_check", [])?
  let native_check = ndb.query("PRAGMA integrity_check", [])?
  let oracle_ok = oracle_check.rows.len() == 1 and cell_key(oracle_check.rows[0][0]) == "t6f6b"
  let native_ok = native_check.rows.len() == 1 and cell_key(native_check.rows[0][0]) == "t6f6b"
  s = note_bool(s, scenario.name + " integrity_check", oracle_ok and native_ok, "ok", rows_shown(query_keys(ndb, "PRAGMA integrity_check")?))
  let oracle_end = query_keys(odb, "PRAGMA schema_version")?
  let native_end = query_keys(ndb, "PRAGMA schema_version")?
  let oracle_delta = schema_delta(oracle_start, oracle_end)
  let native_delta = schema_delta_from_cookie(native_start_cookie, native_end)
  s = note_bool(s, scenario.name + " schema_version delta", oracle_delta == native_delta, f"{oracle_delta}", f"{native_delta}")
  s = compare_query(s, scenario.name + " schema", odb, ndb, "SELECT rowid, type, name, tbl_name, sql FROM sqlite_schema ORDER BY rowid")?
  s = compare_query(s, scenario.name + " foreign_key_check", odb, ndb, "PRAGMA foreign_key_check")?
  for table_name in scenario.tables {
    s = compare_query(s, scenario.name + " info " + table_name, odb, ndb, "SELECT cid, name, \"type\", \"notnull\", dflt_value, pk FROM pragma_table_info('" + table_name + "') ORDER BY cid")?
    s = compare_query(s, scenario.name + " rows " + table_name, odb, ndb, "SELECT rowid, * FROM \"" + table_name + "\" ORDER BY rowid")?
  }
  for sql_text in scenario.queries {
    s = compare_query(s, scenario.name + " query", odb, ndb, sql_text)?
    s = compare_engine_query(s, scenario.name + " query", connection, odb, sql_text)?
  }
  let _ = ndb.close()?
  let _ = odb.close()?
  Ok(s)
}

pure ctas_scenarios() -> List[Scenario] {
  [
    Scenario(name: "ctas_types", statements: [
      "CREATE TABLE ctas_src(i INTEGER, t TEXT, r REAL, n NUMERIC, b BLOB, bare, wide VARCHAR(10), num DECIMAL(5,2))",
      "INSERT INTO ctas_src VALUES(1,'2',3,4,5,6,'7','8'),(9,'x',2.5,'10',x'00ff',NULL,'y',NULL)",
      "CREATE TABLE ctas_all AS SELECT * FROM ctas_src",
      "CREATE TABLE ctas_filtered AS SELECT i, b FROM ctas_src WHERE r > 0",
      "INSERT INTO ctas_all(i, t) VALUES(11, 'z')",
    ], queries: ["SELECT i, typeof(i), t, typeof(t), r, typeof(r), n, typeof(n), b, typeof(b) FROM ctas_all ORDER BY rowid"], tables: ["ctas_all", "ctas_filtered"]),
    Scenario(name: "ctas_expr", statements: [
      "CREATE TABLE ex_src(i INTEGER)",
      "INSERT INTO ex_src VALUES(1),(2)",
      "CREATE TABLE ex AS SELECT 1+2 AS n, 'x' AS t, NULL AS u, 'a'||'b' AS c, abs(-3) AS f, (SELECT max(i) FROM ex_src) AS s, CASE WHEN 1 THEN 'x' END AS cs, CAST('123' AS INTEGER) AS ci, CAST('1.5' AS REAL) AS cr, CAST(2 AS TEXT) AS ct, CAST(3 AS NUMERIC) AS cn, CAST(4 AS BLOB) AS cb",
    ], queries: ["SELECT rowid, * FROM ex ORDER BY rowid"], tables: ["ex"]),
    Scenario(name: "ctas_names", statements: [
      "CREATE TABLE n_dup AS SELECT 1 AS a, 2 AS a, 3 AS a, 4 AS \"x:1\", 5 AS \"x:1\", 6 AS \"x9\", 7 AS \"x9\", 8 AS \"a:b:1\", 9 AS \"a:b:1\"",
      "CREATE TABLE n_true AS SELECT 1 AS true, 2 AS false, 3 AS column1, 4 AS \"Column1\", 5 AS \"select\", 6 AS \"key\", 7 AS \"a b\", 8 AS \"1x\", 9 AS name, 10 AS \"\"",
      "CREATE TABLE n_case AS SELECT 1 AS a, 2 AS A, 3 AS \"A:1\"",
      "CREATE TABLE n_cols(\"true\" TEXT, \"a:9\" INT)",
      "CREATE TABLE n_from_cols AS SELECT \"true\", \"a:9\" FROM n_cols",
    ], queries: ["SELECT * FROM n_dup", "SELECT * FROM n_true"], tables: ["n_dup", "n_true", "n_case", "n_from_cols"]),
    Scenario(name: "ctas_empty_long_quote", statements: [
      "CREATE TABLE em AS SELECT 1 AS a, 'x' AS b WHERE 0",
      "INSERT INTO em VALUES(1, 'y')",
      "CREATE TABLE lng AS SELECT 1 AS aaaaaaaaaaaaaaaaaaaa, 2 AS bbbbbbbbbbbbbbbbbbbb, 3 AS cccccccccccccccccccc",
      "CREATE TABLE \"ta b\" AS SELECT 1 AS aaaaaaaaaaaaaaaaaaaa, 2 AS short",
      "CREATE TABLE \"q\"\"t\" AS SELECT 1 AS \"a\"\"b\", 2 AS short",
    ], queries: ["SELECT rowid, * FROM em ORDER BY rowid", "SELECT * FROM lng"], tables: ["em", "lng", "ta b", "q\"t"]),
    Scenario(name: "ctas_copy_constraints", statements: [
      "CREATE TABLE csrc_p(id INTEGER PRIMARY KEY)",
      "CREATE TABLE csrc(id INTEGER PRIMARY KEY, v TEXT NOT NULL UNIQUE, p INTEGER REFERENCES csrc_p(id) CHECK(v <> ''))",
      "INSERT INTO csrc VALUES(1,'a',NULL)",
      "CREATE TABLE ccopied AS SELECT id, v, p FROM csrc",
      "INSERT INTO ccopied VALUES(1,'a',NULL)",
      "INSERT INTO ccopied VALUES(NULL,NULL,NULL)",
    ], queries: ["SELECT rowid, id, typeof(id), v, p FROM ccopied ORDER BY rowid"], tables: ["ccopied"]),
    Scenario(name: "ctas_existing", statements: [
      "CREATE TABLE e_existing(x)",
      "CREATE TABLE e_existing AS SELECT no_such_column",
      "CREATE TABLE IF NOT EXISTS e_existing AS SELECT no_such_column",
      "CREATE TABLE e_good AS SELECT 1 AS a",
      "CREATE TABLE e_good AS SELECT 2 AS b",
      "CREATE TABLE IF NOT EXISTS e_good AS SELECT 3 AS c",
      "CREATE TABLE e_bad AS SELECT * FROM missing_table",
    ], queries: ["SELECT x FROM e_existing", "SELECT a FROM e_good"], tables: ["e_existing", "e_good"]),
    Scenario(name: "ctas_queries", statements: [
      "CREATE TABLE qsrc(a INTEGER, b TEXT)",
      "INSERT INTO qsrc VALUES(3,'c'),(1,'a'),(2,'b')",
      "CREATE TABLE q_order AS SELECT a, b FROM qsrc ORDER BY a DESC LIMIT 2",
      "CREATE TABLE q_filter AS SELECT a + 1 AS a1 FROM qsrc WHERE a > 1 ORDER BY a",
      "CREATE TABLE q_agg AS SELECT count(*) AS c, max(a) AS m FROM qsrc",
      "CREATE TABLE q_comp AS SELECT 1 AS a UNION ALL SELECT 2",
      "CREATE TABLE q_comp_text AS SELECT 'x' AS s UNION ALL SELECT 'y'",
    ], queries: ["SELECT rowid, * FROM q_order ORDER BY rowid", "SELECT rowid, * FROM q_filter ORDER BY rowid", "SELECT * FROM q_agg", "SELECT rowid, * FROM q_comp ORDER BY rowid", "SELECT rowid, * FROM q_comp_text ORDER BY rowid"], tables: ["q_order", "q_filter", "q_agg", "q_comp", "q_comp_text"]),
  ]
}

pure fk_drop_scenarios() -> List[Scenario] {
  [
    Scenario(name: "fk_drop_noaction", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE fp(id INTEGER PRIMARY KEY)",
      "CREATE TABLE fc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES fp(id))",
      "INSERT INTO fp VALUES(1)",
      "INSERT INTO fc VALUES(10, 1)",
      "DROP TABLE fp",
      "DROP TABLE fc",
      "DROP TABLE fp",
    ], queries: ["SELECT count(*) FROM sqlite_schema"], tables: []),
    Scenario(name: "fk_drop_empty_child", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE ep(id INTEGER PRIMARY KEY)",
      "CREATE TABLE ec(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES ep(id))",
      "DROP TABLE ep",
    ], queries: ["SELECT name FROM sqlite_schema ORDER BY name"], tables: ["ec"]),
    Scenario(name: "fk_drop_cascade", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE cp(id INTEGER PRIMARY KEY)",
      "CREATE TABLE cc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES cp(id) ON DELETE CASCADE)",
      "INSERT INTO cp VALUES(1),(2)",
      "INSERT INTO cc VALUES(10,1),(11,2),(12,NULL)",
      "DROP TABLE cp",
    ], queries: ["SELECT count(*) FROM cc"], tables: ["cc"]),
    Scenario(name: "fk_drop_set_null", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE np(id INTEGER PRIMARY KEY)",
      "CREATE TABLE nc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES np(id) ON DELETE SET NULL)",
      "INSERT INTO np VALUES(1),(2)",
      "INSERT INTO nc VALUES(10,1),(11,2)",
      "DROP TABLE np",
    ], queries: ["SELECT id, pid, typeof(pid) FROM nc ORDER BY id"], tables: ["nc"]),
    Scenario(name: "fk_drop_set_default", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE dp(id INTEGER PRIMARY KEY)",
      "CREATE TABLE dc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES dp(id) ON DELETE SET DEFAULT DEFAULT 99)",
      "INSERT INTO dp VALUES(1)",
      "INSERT INTO dc VALUES(10,1)",
      "DROP TABLE dp",
    ], queries: ["SELECT id, pid FROM dc ORDER BY id"], tables: ["dp", "dc"]),
    Scenario(name: "fk_drop_set_default_null", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE dn_p(id INTEGER PRIMARY KEY)",
      "CREATE TABLE dn_c(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES dn_p(id) ON DELETE SET DEFAULT DEFAULT NULL)",
      "INSERT INTO dn_p VALUES(1)",
      "INSERT INTO dn_c VALUES(10,1)",
      "DROP TABLE dn_p",
    ], queries: ["SELECT id, pid, typeof(pid) FROM dn_c ORDER BY id"], tables: ["dn_c"]),
    Scenario(name: "fk_drop_restrict", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE rp(id INTEGER PRIMARY KEY)",
      "CREATE TABLE rc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES rp(id) ON DELETE RESTRICT)",
      "INSERT INTO rp VALUES(1)",
      "INSERT INTO rc VALUES(10,1)",
      "DROP TABLE rp",
    ], queries: ["SELECT id, pid FROM rc ORDER BY id"], tables: ["rp", "rc"]),
    Scenario(name: "fk_drop_deferred_autocommit", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE dp2(id INTEGER PRIMARY KEY)",
      "CREATE TABLE dc2(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES dp2(id) DEFERRABLE INITIALLY DEFERRED)",
      "INSERT INTO dp2 VALUES(1)",
      "INSERT INTO dc2 VALUES(10,1)",
      "DROP TABLE dp2",
    ], queries: ["SELECT id, pid FROM dc2 ORDER BY id"], tables: ["dp2", "dc2"]),
    Scenario(name: "fk_drop_orphan", statements: [
      "PRAGMA foreign_keys = OFF",
      "CREATE TABLE op(id INTEGER PRIMARY KEY)",
      "CREATE TABLE oc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES op(id))",
      "INSERT INTO op VALUES(1)",
      "INSERT INTO oc VALUES(10,9)",
      "PRAGMA foreign_keys = ON",
      "DROP TABLE op",
    ], queries: ["SELECT id, pid FROM oc ORDER BY id"], tables: ["oc"]),
    Scenario(name: "fk_drop_self", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE sp(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES sp(id) ON DELETE CASCADE)",
      "INSERT INTO sp VALUES(1,1),(2,1)",
      "DROP TABLE sp",
    ], queries: ["SELECT name FROM sqlite_schema ORDER BY name"], tables: []),
    Scenario(name: "fk_drop_multi_child", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE mp(id INTEGER PRIMARY KEY)",
      "CREATE TABLE mc1(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES mp(id) ON DELETE CASCADE)",
      "CREATE TABLE mc2(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES mp(id) ON DELETE RESTRICT)",
      "INSERT INTO mp VALUES(1)",
      "INSERT INTO mc1 VALUES(10,1)",
      "INSERT INTO mc2 VALUES(11,1)",
      "DROP TABLE mp",
    ], queries: ["SELECT (SELECT count(*) FROM mc1), (SELECT count(*) FROM mc2)"], tables: ["mp", "mc1", "mc2"]),
    Scenario(name: "fk_drop_off", statements: [
      "PRAGMA foreign_keys = OFF",
      "CREATE TABLE fp_off(id INTEGER PRIMARY KEY)",
      "CREATE TABLE fc_off(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES fp_off(id))",
      "INSERT INTO fp_off VALUES(1)",
      "INSERT INTO fc_off VALUES(10,1)",
      "DROP TABLE fp_off",
    ], queries: ["SELECT id, pid FROM fc_off ORDER BY id"], tables: ["fc_off"]),
    Scenario(name: "fk_drop_deferred_rollback", statements: [
      "PRAGMA foreign_keys = ON",
      "CREATE TABLE tp(id INTEGER PRIMARY KEY)",
      "CREATE TABLE tc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES tp(id) DEFERRABLE INITIALLY DEFERRED)",
      "INSERT INTO tp VALUES(1)",
      "INSERT INTO tc VALUES(10,1)",
      "BEGIN",
      "DROP TABLE tp",
      "ROLLBACK",
    ], queries: ["SELECT id FROM tp", "SELECT id, pid FROM tc"], tables: ["tp", "tc"]),
  ]
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var stats = zero_stats()
  for scenario in ctas_scenarios() {
    stats = run_scenario(dir, scenario, stats)?
  }
  for scenario in fk_drop_scenarios() {
    stats = run_scenario(dir, scenario, stats)?
  }
  let negative_expected: List[List[Str]] = [["i1", "ta"]]
  let negative_same: List[List[Str]] = [["i1", "ta"]]
  let negative_changed: List[List[Str]] = [["i1", "tb"]]
  let negative_short: List[List[Str]] = []
  let negative = rows_equal(negative_expected, negative_same) and !rows_equal(negative_expected, negative_changed) and !rows_equal(negative_expected, negative_short)
  assert negative, "a deliberately wrong row comparison must be detected"
  let _ = note_bool(stats, "negative control", negative, "caught", "missed")
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} negative_control={negative} disagreements={stats.disagreements}"
  print "reference ok"
}
