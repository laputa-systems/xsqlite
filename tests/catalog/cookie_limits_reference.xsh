##! Reference test for the schema-cookie write limit: a DDL change on a connection whose snapshot overlay is larger than 1000 pages must bump the schema cookie with the connection's own limits (dirty_pages), not the storage default of 1000; the schema after the same DDL matches SQLite 3.54.1; and a connection with a small dirty_pages limit still fails with ResourceLimit("dirty_pages").

use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use sqlite

type Stats = {comparisons: Int, disagreements: Int, negative_controls: Int, reported: Int}

pure lim(dirty: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: dirty, sort_rows: 1000000)
}

proc note(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = Stats(comparisons: stats_in.comparisons + 1, disagreements: stats_in.disagreements, negative_controls: stats_in.negative_controls, reported: stats_in.reported)
  if !ok {
    stats.disagreements += 1
    if stats.reported < 20 {
      stats.reported += 1
      print f"MISMATCH {label}: expected [{expected}] actual [{actual}]"
    }
  }
  stats
}

proc step_sql(connection: conn.Connection, sql_text: Str, parameters: List[value.Value]) -> Result[conn.Execution, failure.DbError] {
  let maybe = parser.parse_next(sql_text, lim(1000000))?
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  engine.execute(connection, parsed, parameters)
}

proc drain(rows: Stream[List[value.Value]]) -> Result[Unit, failure.DbError] {
  let attempt = try {
    for row in rows {}
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(()),
    Err(_) => Err(failure.DbError.Misuse(message: "cursor stream failed")),
  }
}

proc run_statement(connection: conn.Connection, sql_text: Str, parameters: List[value.Value]) -> Result[conn.Connection, failure.DbError] {
  let called = step_sql(connection, sql_text, parameters)?
  drain(called.cursor.rows)?
  Ok(called.connection)
}

proc schema_text(connection: conn.Connection) -> Result[Str, failure.DbError] {
  let called = step_sql(connection, "SELECT group_concat(item, '|') FROM (SELECT name || ':' || type || ':' || tbl_name AS item FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name)", [])?
  var out = ""
  let attempt = try {
    for row in called.cursor.rows {
      match row[0] {
        value.SqlText(t) => out = t.utf8() ?? "",
        else => out = "",
      }
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(out),
    Err(_) => Err(failure.DbError.Misuse(message: "cursor stream failed")),
  }
}

proc grow(connection: conn.Connection, rows: Int, big: Bytes) -> Result[conn.Connection, failure.DbError] {
  var current = run_statement(connection, "CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)", [])?
  var i = 0
  while i < rows {
    current = run_statement(current, "INSERT INTO t VALUES(?, ?)", [value.SqlInt(i), value.SqlText(big)])?
    i += 1
  }
  Ok(current)
}

pure big_text(bytes_count: Int) -> Bytes {
  var pieces: List[Str] = []
  var i = 0
  while i < bytes_count {
    pieces += ["abcdefghij"]
    i += 10
  }
  bytes.from_text(pieces.join("")) ?? b""
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  let oracle_path = dir / "cookie_limits_oracle.db"
  let _ = oracle_path.remove()
  let odb = sqlite.open(oracle_path)?
  var stats = Stats(comparisons: 0, disagreements: 0, negative_controls: 0, reported: 0)
  let big = big_text(9000)
  var connection = engine.open_memory(conn.OpenCreate, lim(100000))?
  connection = grow(connection, 500, big)?
  let pages = connection.snapshot.overlay.len()
  stats = note(stats, "overlay above 1000 pages", pages > 1000, ">1000", f"{pages}")
  let _ = odb.execute("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)")?
  for view_sql in ["CREATE VIEW v1 AS SELECT a FROM t", "CREATE VIEW v2 AS SELECT b FROM t", "CREATE VIEW v3 AS SELECT a, b FROM t"] {
    connection = run_statement(connection, view_sql, [])?
    let _ = odb.execute(view_sql)?
  }
  let made = schema_text(connection)?
  let oracle_made = odb.query("SELECT group_concat(item, '|') FROM (SELECT name || ':' || type || ':' || tbl_name AS item FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name)")
  var oracle_text = ""
  match oracle_made {
    Ok(answer) => { for row in answer.rows { for cell in row { let anycell: Any = cell; if anycell is Str { oracle_text = anycell } } } },
    Err(error) => { print f"oracle query failed: {error.message}" },
  }
  stats = note(stats, "schema with three views", made == oracle_text, oracle_text, made)
  stats = note(stats, "three views present", ("v1:view" in made) and ("v2:view" in made) and ("v3:view" in made), "v1,v2,v3", made)
  var drop_errors = 0
  for drop_sql in ["DROP VIEW v1", "DROP VIEW v2", "DROP VIEW v3"] {
    match run_statement(connection, drop_sql, []) {
      Ok(next) => { connection = next },
      Err(error) => { drop_errors += 1; print f"drop failed: {drop_sql}" },
    }
    let _ = odb.execute(drop_sql)?
  }
  stats = note(stats, "all drops succeeded over 1000 overlay pages", drop_errors == 0, "0", f"{drop_errors}")
  let after = schema_text(connection)?
  let oracle_after = odb.query("SELECT group_concat(item, '|') FROM (SELECT name || ':' || type || ':' || tbl_name AS item FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name)")
  var oracle_after_text = ""
  match oracle_after {
    Ok(answer) => { for row in answer.rows { for cell in row { let anycell: Any = cell; if anycell is Str { oracle_after_text = anycell } } } },
    Err(error) => { print f"oracle query failed: {error.message}" },
  }
  stats = note(stats, "schema after drops matches sqlite", after == oracle_after_text, oracle_after_text, after)
  stats = note(stats, "views gone from schema", ":view:" not in after, "no views", after)
  # negative control: the same DDL on a connection with dirty_pages 500 must fail with ResourceLimit("dirty_pages")
  let with_view = run_statement(connection, "CREATE VIEW vt AS SELECT a FROM t", [])?
  let tight = conn.Connection(mode: with_view.mode, snapshot: with_view.snapshot, schema: with_view.schema, state: with_view.state, journal: with_view.journal, sync: with_view.sync, limits: lim(500), foreign_keys: with_view.foreign_keys, savepoints: with_view.savepoints, last_rowid: with_view.last_rowid, changes: with_view.changes, total_changes: with_view.total_changes, pragmas: with_view.pragmas, attached: with_view.attached)
  let refused = step_sql(tight, "DROP VIEW vt", [])
  var refused_ok = false
  match refused {
    Ok(execution) => {
      refused_ok = false
      let _ = drain(execution.cursor.rows)
    },
    Err(error) => match error {
      failure.DbError.ResourceLimit {limit, ..} => { refused_ok = limit == "dirty_pages" },
      else => { refused_ok = false },
    },
  }
  stats = Stats(comparisons: stats.comparisons, disagreements: stats.disagreements, negative_controls: stats.negative_controls + 1, reported: stats.reported)
  stats = note(stats, "tight dirty_pages refuses DROP VIEW", refused_ok, "ResourceLimit dirty_pages", f"{refused_ok}")
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"cookie_limits_reference comparisons={stats.comparisons} negative_controls={stats.negative_controls} disagreements={stats.disagreements}"
  print "COOKIE LIMITS REFERENCE PASSED"
}
