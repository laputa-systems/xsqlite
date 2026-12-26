##! Reference comparison for FTS5 virtual tables through the SQL engine: CREATE VIRTUAL TABLE, DML, MATCH, bm25, storage classes, SQLite's FTS5 integrity-check on an engine-written database, unsupported modules/options/commands and a negative control.

use bytes
use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use src.storage.tree.source
use sqlite

type Stats = {comparisons: Int, mismatches: Int, reported: Int, negative: Int}
type UnsupportedCase = {sql: Str, feature: Str}
type UnsupportedOutcome = {refused: Bool, feature: Str}

const MAX_REPORT = 30

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 100, compound_terms: 100, columns: 100, parameters: 100, trigger_depth: 10, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_stats() -> Stats {
  Stats(comparisons: 0, mismatches: 0, reported: 0, negative: 0)
}

proc note(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = Stats(comparisons: stats_in.comparisons + 1, mismatches: stats_in.mismatches, reported: stats_in.reported, negative: stats_in.negative)
  if !ok {
    stats.mismatches += 1
    if stats.reported < MAX_REPORT {
      stats.reported += 1
      print f"MISMATCH {label}: expected [{expected}] actual [{actual}]"
    }
  }
  stats
}

proc check_bool(stats: Stats, label: Str, flag: Bool, expected: Str, actual: Str) -> Stats {
  note(stats, label, flag, expected, actual)
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note(stats, label, expected == actual, expected, actual)
}

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
}

pure cell_key(cell) -> Str {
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
    value.SqlInt(number_value) => "i" + f"{number_value}",
    value.SqlReal(number_value) => "r" + real_bits(number_value).hex(),
    value.SqlText(data) => "t" + data.hex(),
    value.SqlBlob(data) => "b" + data.hex(),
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

proc snapshot_pages(snapshot: cpage.Snapshot) -> Result[Bytes] {
  var parts: List[Bytes] = []
  var number = 1
  while number <= snapshot.page_count {
    parts += [source.read_page(snapshot, number)?]
    number += 1
  }
  Ok(bytes.concat(parts))
}

proc run_statement(connection: conn.Connection, sql_text: Str) -> Result[conn.Execution] {
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null {
    return Err(failure.DbError.Misuse(message: "empty statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  engine.execute(connection, parsed, [])
}

proc sqlite_rows(db, sql_text: Str) -> Result[List[List[Str]]] {
  let answer = db.query(sql_text)?
  var out: List[List[Str]] = []
  for row in answer.rows {
    var cells: List[Str] = []
    for cell in row {
      cells += [cell_key(cell)]
    }
    out += [cells]
  }
  Ok(out)
}

proc engine_rows(connection: conn.Connection, sql_text: Str) -> Result[List[List[Str]]] {
  let execution = run_statement(connection, sql_text)?
  var out: List[List[Str]] = []
  let attempt = try {
    for row in execution.cursor.rows {
      var cells: List[Str] = []
      for item in row {
        cells += [value_key(item)]
      }
      out += [cells]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(out),
    Err(error) => Err(to_db_error(error)),
  }
}

proc check_rows(stats_in: Stats, label: Str, expected: List[List[Str]], actual: List[List[Str]]) -> Stats {
  var stats = stats_in
  let same = rows_equal(expected, actual)
  stats = note(stats, label, same, row_summary(expected), row_summary(actual))
  stats
}

pure rows_equal(expected: List[List[Str]], actual: List[List[Str]]) -> Bool {
  if expected.len() != actual.len() { return false }
  var index = 0
  while index < expected.len() {
    if expected[index] != actual[index] { return false }
    index += 1
  }
  true
}

pure row_summary(rows: List[List[Str]]) -> Str {
  var parts: List[Str] = []
  for row in rows {
    parts += [row.join(",")]
  }
  let text = parts.join(" ; ")
  if text.byte_len() > 400 {
    return text.byte_slice(offset: 0, length: 400)
  }
  text
}

proc check_integrity(stats_in: Stats, db, table_name: Str) -> Stats {
  let sql_text = f"INSERT INTO {table_name}({table_name}) VALUES('integrity-check')"
  var ok = false
  var detail = "ok"
  match db.execute(sql_text) {
    Ok(_) => {},
    Err(error) => {
      detail = error.message
    },
  }
  if detail == "ok" { ok = true }
  note(stats_in, "sqlite fts5 integrity-check " + table_name, ok, "ok", detail)
}

proc unsupported_outcome(connection: conn.Connection, sql_text: Str) -> Result[UnsupportedOutcome] {
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null {
    return Ok(UnsupportedOutcome(refused: false, feature: "empty"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  match engine.execute(connection, parsed, []) {
    Ok(_) => Ok(UnsupportedOutcome(refused: false, feature: "none")),
    Err(error) => match error {
      failure.DbError.Unsupported {feature, ..} => Ok(UnsupportedOutcome(refused: true, feature: feature)),
      failure.DbError.Sql {..} => Ok(UnsupportedOutcome(refused: true, feature: "sql")),
      else => Ok(UnsupportedOutcome(refused: true, feature: "other")),
    },
  }
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  let db_path = dir / "fts_engine_reference.db"
  let _ = db_path.remove()
  var stats = zero_stats()
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  let setup = [
    "CREATE VIRTUAL TABLE docs USING fts5(title, body, tag UNINDEXED)",
    "INSERT INTO docs VALUES ('Hello World', 'the quick brown fox', 'a'), ('Hello Again', 'quick brown fox jumps over lazy dog', 'b'), ('Café Notes', 'résumé naïve coöperate', 'c'), ('Deja Vu', 'the quick brown fox', 'd'), ('Empty Body', NULL, 'e'), ('Plain Title', 'hello from the body', 'f')",
    "INSERT INTO docs(rowid, title, body, tag) VALUES (10, 'Delta', 'fourth doc quick', 'x')",
    "UPDATE docs SET body = 'updated quick text' WHERE rowid = 1",
    "DELETE FROM docs WHERE rowid = 4",
    "INSERT OR REPLACE INTO docs(rowid, title, body, tag) VALUES (2, 'Replaced', 'quick replacement', 'bb')",
    "INSERT OR IGNORE INTO docs(rowid, title, body, tag) VALUES (3, 'ignored', 'quick', 'ig')",
    "CREATE TABLE src(id INTEGER PRIMARY KEY, txt TEXT)",
    "INSERT INTO src VALUES (20, 'red apple'), (21, 'green pear')",
    "INSERT INTO docs(rowid, title, body, tag) SELECT id, txt, 'from src quick', 'src' FROM src",
    "INSERT INTO docs(docs) VALUES('rebuild')",
    "CREATE VIRTUAL TABLE typed USING fts5(v, tag UNINDEXED)",
    "INSERT INTO typed VALUES (42, 'int'), (1.5, 'real'), (NULL, 'null'), ('', 'empty'), (x'616263', 'blob')",
  ]
  for sql_text in setup {
    let outcome = run_statement(connection, sql_text)?
    connection = outcome.connection
  }
  let image = snapshot_pages(connection.snapshot)?
  let _ = db_path.write(image)?
  let db = sqlite.open(db_path)?
  stats = check_integrity(stats, db, "docs")
  stats = check_integrity(stats, db, "typed")
  let queries = [
    "SELECT rowid, title, tag FROM docs ORDER BY rowid",
    "SELECT rowid, title, typeof(body), body FROM docs ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'hello' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'HELLO' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'quick' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'cafe' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'naive' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH '\"quick brown\"' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'qui*' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'hello OR café' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'quick NOT lazy' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'quick AND (brown OR lazy)' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'title:hello' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH '{title body}:quick' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'body:NEAR(quick fox, 1)' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE title MATCH 'hello' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE body MATCH 'quick brown' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE tag MATCH 'a' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'quick' AND tag = 'a' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'quick' AND rowid > 2 ORDER BY rowid",
    "SELECT rowid FROM docs WHERE rowid IN (1, 3, 10, 999) ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'quick' ORDER BY bm25(docs), rowid",
    "SELECT rowid, bm25(docs) FROM docs WHERE docs MATCH 'quick' ORDER BY bm25(docs), rowid",
    "SELECT count(*), min(rowid), max(rowid) FROM docs WHERE docs MATCH 'quick'",
    "SELECT rowid, typeof(v), quote(v) FROM typed ORDER BY rowid",
    "SELECT rowid, tag FROM typed ORDER BY rowid",
    "SELECT rowid FROM typed WHERE typed MATCH '42'",
    "SELECT rowid FROM typed WHERE typed MATCH '1' ORDER BY rowid",
    "SELECT rowid FROM typed WHERE typed MATCH 'abc'",
    "SELECT rowid FROM docs WHERE docs MATCH '{title}:hello' ORDER BY rowid",
    "SELECT rowid FROM docs WHERE docs MATCH 'tag:a' ORDER BY rowid",
  ]
  var query_index = 0
  for sql_text in queries {
    let expected = sqlite_rows(db, sql_text)?
    let actual = engine_rows(connection, sql_text)?
    stats = check_rows(stats, f"query {query_index} " + sql_text, expected, actual)
    query_index += 1
  }
  let unsupported = [
    UnsupportedCase(sql: "CREATE VIRTUAL TABLE rt USING rtree(id, minx, maxx, miny, maxy)", feature: "virtual table"),
    UnsupportedCase(sql: "CREATE VIRTUAL TABLE c1 USING fts5(a, content='ext')", feature: "fts5-external-content"),
    UnsupportedCase(sql: "CREATE VIRTUAL TABLE c2 USING fts5(a, prefix='2 3')", feature: "fts5-prefix"),
    UnsupportedCase(sql: "CREATE VIRTUAL TABLE c3 USING fts5(a, tokenize='porter')", feature: "fts5-tokenize-porter"),
    UnsupportedCase(sql: "INSERT INTO docs(docs) VALUES('merge')", feature: "fts5-command"),
  ]
  for item in unsupported {
    let outcome = unsupported_outcome(connection, item.sql)?
    stats = check_bool(stats, "refused " + item.sql, outcome.refused, "true", "false")
    stats = check_text(stats, "feature " + item.sql, item.feature, outcome.feature)
  }
  let bogus = unsupported_outcome(connection, "INSERT INTO docs(docs) VALUES('bogus')")?
  stats = check_bool(stats, "bogus command refused", bogus.refused, "true", "false")
  stats = check_text(stats, "bogus command feature", "sql", bogus.feature)
  let expected_rows: List[List[Str]] = [["i1"], ["i2"]]
  let wrong_rows: List[List[Str]] = [["i1"], ["i3"]]
  let negative_caught = rows_equal(expected_rows, expected_rows) and !rows_equal(expected_rows, wrong_rows)
  stats = check_bool(stats, "negative control caught", negative_caught, "caught", "missed")
  stats = Stats(comparisons: stats.comparisons, mismatches: stats.mismatches, reported: stats.reported, negative: stats.negative + 1)
  let _ = db.close()?
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  print f"engine fts reference comparisons={stats.comparisons} mismatches={stats.mismatches} negative={stats.negative}"
  print "ENGINE FTS REFERENCE PASSED"
}
