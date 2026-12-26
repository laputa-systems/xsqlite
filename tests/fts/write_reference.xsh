##! Reference tests for FTS5 writes against SQLite 3.54.1: shadow-table creation, inserts with rowid conflicts, updates, deletes, rebuild, optimize, integrity-check, value classes, multi-leaf segments and SQLite-created inputs, checked by SQLite's FTS5 integrity-check, typed rows and MATCH results, with a negative control.

use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.fts.read as ftsr
use src.fts.write as ftsw
use src.rel.value.number
use src.sql.parser
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.space
use src.storage.tree.index_write
use src.storage.tree.source
use src.storage.tree.table_write
use sqlite

type SqlCell = Union[Int, Float, Str, Bytes]?
type Stats = {comparisons: Int, mismatches: Int, reported: Int, negative_checks: Int}
type ParsedCreate = {stmt: ast.CreateVirtual, text: Str}
type Created = {snapshot: cpage.Snapshot, stmt: ast.CreateVirtual, text: Str}

const MAX_COMPARISONS_REPORT = 30

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 100000, sort_rows: 10000)
}

pure zero_stats() -> Stats {
  Stats(comparisons: 0, mismatches: 0, reported: 0, negative_checks: 0)
}

proc note(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = Stats(comparisons: stats_in.comparisons + 1, mismatches: stats_in.mismatches, reported: stats_in.reported, negative_checks: stats_in.negative_checks)
  if !ok {
    stats.mismatches += 1
    if stats.reported < MAX_COMPARISONS_REPORT {
      stats.reported += 1
      print f"MISMATCH {label}: expected [{expected}] actual [{actual}]"
    }
  }
  stats
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  note(stats, label, expected == actual, expected, actual)
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note(stats, label, expected == actual, f"{expected}", f"{actual}")
}

proc check_bool(stats: Stats, label: Str, expected: Bool, actual: Bool) -> Stats {
  let expected_text = if expected { "true" } else { "false" }
  let actual_text = if actual { "true" } else { "false" }
  note(stats, label, expected == actual, expected_text, actual_text)
}

proc check_list(stats_in: Stats, label: Str, expected: List[Str], actual: List[Str]) -> Stats {
  let ok = expected == actual
  var expected_text = expected.join(" ; ")
  var actual_text = actual.join(" ; ")
  if expected_text.byte_len() > 500 { expected_text = expected_text.byte_slice(offset: 0, length: 500) }
  if actual_text.byte_len() > 500 { actual_text = actual_text.byte_slice(offset: 0, length: 500) }
  note(stats_in, label, ok, expected_text, actual_text)
}

pure text_value(text: Str) -> value.Value {
  value.SqlText(bytes.from_text(text))
}

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
}

pure sql_cell_key(cell: SqlCell) -> Str {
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

pure cell_int(cell: SqlCell) -> Int {
  let dynamic: Any = cell
  if dynamic is Int { return dynamic }
  -999999
}

pure cell_text(cell: SqlCell) -> Str {
  let dynamic: Any = cell
  if dynamic is Str { return dynamic }
  if dynamic is Int { return f"{dynamic}" }
  ""
}

pure sql_quote_text(text: Str) -> Str {
  "'" + text.replace("'", with: "''") + "'"
}

pure sql_literal(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL",
    value.SqlInt(number_value) => f"{number_value}",
    value.SqlReal(number_value) => match number.real_to_text(number_value) {
      value.SqlText(data) => sql_quote_text(data.decode_lossy()),
      else => "NULL",
    },
    value.SqlText(data) => sql_quote_text(data.decode_lossy()),
    value.SqlBlob(data) => "x'" + data.hex() + "'",
  }
}

proc fresh_path(path: Path) -> Result[Unit] {
  if path.exists() ?? false {
    let _ = path.remove()?
  }
  Ok(())
}

proc materialize(snapshot: cpage.Snapshot, path: Path) -> Result[Unit] {
  var parts: List[Bytes] = []
  for number in range(1, snapshot.page_count + 1) {
    parts += [source.read_page(snapshot, number)?]
  }
  match path.write(bytes.concat(parts)) {
    Ok(_) => Ok(()),
    Err(error) => Err(failure.DbError.Io(operation: "write database", message: error.message)),
  }
}

proc parse_create(sql_text: Str, limits: transaction.Limits) -> Result[ParsedCreate, failure.DbError] {
  let maybe = parser.parse_next(sql_text, limits)?
  if maybe == null {
    return Err(failure.DbError.Misuse(message: "empty CREATE statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  match parsed.statement {
    ast.MakeVirtual(stmt) => Ok(ParsedCreate(stmt: stmt, text: parsed.text)),
    else => Err(failure.DbError.Misuse(message: "statement is not CREATE VIRTUAL TABLE")),
  }
}

proc create_from_sql(snapshot: cpage.Snapshot, sql_text: Str, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let parsed = parse_create(sql_text, limits)?
  ftsw.create_virtual(snapshot, parsed.stmt, parsed.text, limits)
}

proc sqlite_exec(db, statement: Str) -> Result[Unit] {
  let _ = db.execute(statement)?
  Ok(())
}

proc sqlite_exec_list(db, statements: List[Str]) -> Result[Unit] {
  for statement in statements {
    let _ = db.execute(statement)?
  }
  Ok(())
}

proc sqlite_row_keys(db, query_sql: Str) -> Result[List[Str]] {
  let answer = db.query(query_sql)?
  var keys: List[Str] = []
  for row in answer.rows {
    var parts: List[Str] = []
    for cell in row {
      parts += [sql_cell_key(cell)]
    }
    keys += [parts.join("|")]
  }
  Ok(keys)
}

proc sqlite_single_int(db, query_sql: Str) -> Result[Int] {
  let answer = db.query(query_sql)?
  if answer.rows.len() != 1 or answer.rows[0].len() != 1 {
    return Err(failure.DbError.Misuse(message: "query did not return one integer: " + query_sql))
  }
  Ok(cell_int(answer.rows[0][0]))
}

proc sqlite_match_rowids(db, table_name: Str, expression: Str) -> Result[List[Str]] {
  let query_sql = "SELECT rowid FROM " + table_name + " WHERE " + table_name + " MATCH " + sql_quote_text(expression) + " ORDER BY rowid"
  let answer = db.query(query_sql)?
  var ids: List[Str] = []
  for row in answer.rows {
    ids += [f"{cell_int(row[0])}"]
  }
  Ok(ids)
}

proc native_content_keys(snapshot: cpage.Snapshot, table_name: Str, limits: transaction.Limits) -> Result[List[Str]] {
  let rows = ftsw.content_rows(snapshot, table_name, limits)?
  var keys: List[Str] = []
  for row in rows {
    var parts: List[Str] = ["i" + f"{row.rowid}"]
    for item in row.values {
      parts += [value_key(item)]
    }
    keys += [parts.join("|")]
  }
  Ok(keys)
}

proc native_match_rowids(snapshot: cpage.Snapshot, table_name: Str, expression: Str, limits: transaction.Limits) -> Result[List[Str]] {
  let index = ftsr.open(snapshot, table_name, limits)?
  let rowids = ftsr.match_rows(index, expression, limits)?
  var ids: List[Str] = []
  for rowid in rowids {
    ids += [f"{rowid}"]
  }
  Ok(ids)
}

proc verify_snapshot(
  stats_in: Stats,
  label: Str,
  snapshot: cpage.Snapshot,
  path: Path,
  table_name: Str,
  ref_db,
  queries: List[Str],
  limits: transaction.Limits,
) -> Result[Stats] {
  var stats = stats_in
  materialize(snapshot, path)?
  let our_db = sqlite.open(path)?
  let integrity = our_db.query("PRAGMA integrity_check")?
  let integrity_text = if integrity.rows.len() == 1 { cell_text(integrity.rows[0][0]) } else { "extra rows" }
  stats = check_text(stats, label + " pragma integrity_check", "ok", integrity_text)
  match try { sqlite_exec(our_db, "INSERT INTO " + table_name + "(" + table_name + ") VALUES ('integrity-check')")? } {
    Ok(_) => { stats = note(stats, label + " sqlite fts5 integrity-check", true, "ok", "ok") },
    Err(error) => { stats = note(stats, label + " sqlite fts5 integrity-check", false, "ok", error.message) },
  }
  let select_sql = "SELECT rowid, * FROM " + table_name + " ORDER BY rowid"
  let ref_rows = sqlite_row_keys(ref_db, select_sql)?
  let our_rows = sqlite_row_keys(our_db, select_sql)?
  stats = check_list(stats, label + " sqlite rows", ref_rows, our_rows)
  let native_rows = native_content_keys(snapshot, table_name, limits)?
  stats = check_list(stats, label + " native content rows", ref_rows, native_rows)
  for expression in queries {
    let ref_ids = sqlite_match_rowids(ref_db, table_name, expression)?
    let our_ids = sqlite_match_rowids(our_db, table_name, expression)?
    stats = check_list(stats, label + " sqlite match [" + expression + "]", ref_ids, our_ids)
    let native_ids = native_match_rowids(snapshot, table_name, expression, limits)?
    stats = check_list(stats, label + " native match [" + expression + "]", ref_ids, native_ids)
  }
  our_db.close()
  Ok(stats)
}

proc check_error_corrupt(result: Result[Unit, failure.DbError]) -> Bool {
  match result {
    Err(failure.DbError.Corrupt {..}) => true,
    else => false,
  }
}

proc scenario_fresh(stats_in: Stats, limits: transaction.Limits, ref_path: Path, our_path: Path) -> Result[Stats] {
  var stats = stats_in
  fresh_path(ref_path)?
  fresh_path(our_path)?
  let ref = sqlite.open(ref_path)?
  defer { ref.close() }
  let create_sql = "CREATE VIRTUAL TABLE docs USING fts5(title, body, tag UNINDEXED)"
  let _ = ref.execute(create_sql)?
  var snapshot = space.new_database(4096)?
  snapshot = create_from_sql(snapshot, create_sql, limits)?

  materialize(snapshot, our_path)?
  let schema_probe = sqlite.open(our_path)?
  let schema_sql = "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY rowid"
  stats = check_list(stats, "fresh schema rows", sqlite_row_keys(ref, schema_sql)?, sqlite_row_keys(schema_probe, schema_sql)?)
  schema_probe.close()

  let first_inputs: List[ftsw.RowInput] = [
    ftsw.RowInput(rowid: 1, values: [text_value("Hello World"), text_value("the quick brown fox"), text_value("a")]),
    ftsw.RowInput(rowid: 10, values: [text_value("Café Notes"), text_value("résumé naïve coöperate"), text_value("c")]),
  ]
  let first = ftsw.insert_rows(snapshot, "docs", first_inputs, ast.ConflictDefault, limits)?
  snapshot = first.snapshot
  let _ = ref.execute("INSERT INTO docs(rowid,title,body,tag) VALUES (1,'Hello World','the quick brown fox','a'),(10,'Café Notes','résumé naïve coöperate','c')")?
  stats = check_int(stats, "insert first changes", 2, first.changes)
  stats = check_int(stats, "insert first last_rowid", sqlite_single_int(ref, "SELECT last_insert_rowid()")?, first.last_rowid ?? -1)

  let second_inputs: List[ftsw.RowInput] = [
    ftsw.RowInput(rowid: null, values: [text_value("Plain Title"), text_value("hello from the body"), value.SqlNull]),
    ftsw.RowInput(rowid: null, values: [text_value("Empty Body"), value.SqlNull, text_value("e")]),
  ]
  let second = ftsw.insert_rows(snapshot, "docs", second_inputs, ast.ConflictDefault, limits)?
  snapshot = second.snapshot
  let _ = ref.execute("INSERT INTO docs(title,body,tag) VALUES ('Plain Title','hello from the body',NULL),('Empty Body',NULL,'e')")?
  stats = check_int(stats, "insert auto changes", 2, second.changes)
  stats = check_int(stats, "insert auto last_rowid", sqlite_single_int(ref, "SELECT last_insert_rowid()")?, second.last_rowid ?? -1)

  let select_sql = "SELECT rowid, * FROM docs ORDER BY rowid"
  stats = check_list(stats, "fresh content rows", sqlite_row_keys(ref, select_sql)?, native_content_keys(snapshot, "docs", limits)?)

  let duplicate_input: List[ftsw.RowInput] = [ftsw.RowInput(rowid: 10, values: [text_value("duplicate"), text_value("duplicate"), text_value("d")])]
  let before_duplicate = snapshot
  match ftsw.insert_rows(snapshot, "docs", duplicate_input, ast.ConflictDefault, limits) {
    Ok(_) => { stats = check_bool(stats, "duplicate rowid rejected", true, false) },
    Err(failure.DbError.Constraint {..}) => { stats = check_bool(stats, "duplicate rowid rejected", true, true) },
    Err(error) => { stats = check_bool(stats, "duplicate rowid rejected", true, false); print f"duplicate unexpected error {error.message}" },
  }
  stats = check_list(stats, "duplicate leaves snapshot unchanged", native_content_keys(before_duplicate, "docs", limits)?, native_content_keys(snapshot, "docs", limits)?)

  let ignored = ftsw.insert_rows(snapshot, "docs", duplicate_input, ast.ConflictIgnore, limits)?
  snapshot = ignored.snapshot
  let _ = ref.execute("INSERT OR IGNORE INTO docs(rowid,title,body,tag) VALUES (10,'duplicate','duplicate','d')")?
  stats = check_int(stats, "ignore changes", 0, ignored.changes)
  stats = check_int(stats, "ignore sqlite changes", 0, sqlite_single_int(ref, "SELECT changes()")?)
  stats = check_list(stats, "ignore keeps rows", sqlite_row_keys(ref, select_sql)?, native_content_keys(snapshot, "docs", limits)?)

  let replaced_input: List[ftsw.RowInput] = [ftsw.RowInput(rowid: 10, values: [text_value("Café Replaced"), text_value("new text café"), text_value("x")])]
  let replaced = ftsw.insert_rows(snapshot, "docs", replaced_input, ast.ConflictReplace, limits)?
  snapshot = replaced.snapshot
  let _ = ref.execute("INSERT OR REPLACE INTO docs(rowid,title,body,tag) VALUES (10,'Café Replaced','new text café','x')")?
  stats = check_int(stats, "replace changes", 1, replaced.changes)
  stats = check_int(stats, "replace last_rowid", 10, replaced.last_rowid ?? -1)
  stats = check_int(stats, "replace sqlite changes", 1, sqlite_single_int(ref, "SELECT changes()")?)
  stats = check_list(stats, "replace rows", sqlite_row_keys(ref, select_sql)?, native_content_keys(snapshot, "docs", limits)?)

  let ignore_batch: List[ftsw.RowInput] = [
    ftsw.RowInput(rowid: 2, values: [text_value("B two"), text_value("two text"), text_value("t2")]),
    ftsw.RowInput(rowid: 1, values: [text_value("A duplicate"), text_value("dup"), text_value("x")]),
    ftsw.RowInput(rowid: 3, values: [text_value("C three"), text_value("three text"), text_value("t3")]),
  ]
  let ignored_batch = ftsw.insert_rows(snapshot, "docs", ignore_batch, ast.ConflictIgnore, limits)?
  snapshot = ignored_batch.snapshot
  let _ = ref.execute("INSERT OR IGNORE INTO docs(rowid,title,body,tag) VALUES (2,'B two','two text','t2'),(1,'A duplicate','dup','x'),(3,'C three','three text','t3')")?
  stats = check_int(stats, "ignore batch changes", 2, ignored_batch.changes)
  stats = check_int(stats, "ignore batch last_rowid", 3, ignored_batch.last_rowid ?? -1)
  stats = check_int(stats, "ignore batch sqlite changes", 2, sqlite_single_int(ref, "SELECT changes()")?)
  stats = check_list(stats, "ignore batch rows", sqlite_row_keys(ref, select_sql)?, native_content_keys(snapshot, "docs", limits)?)

  let queries: List[Str] = ["hello", "quick", "café", "cafe", "he*", "\"quick brown\"", "title:hello", "body:hello", "tag:aa", "quick AND fox", "quick NOT lazy"]
  stats = verify_snapshot(stats, "fresh", snapshot, our_path, "docs", ref, queries, limits)?

  let rows_now = ftsw.content_rows(snapshot, "docs", limits)?
  var next_rows: List[ftsw.ContentRow] = []
  for row in rows_now {
    if row.rowid == 1 {
      next_rows += [ftsw.ContentRow(rowid: 1, values: [row.values[0], value.SqlNull, text_value("aa")])]
    } else if row.rowid == 10 {
      next_rows += [ftsw.ContentRow(rowid: 10, values: [text_value("Café Replaced extra"), row.values[1], row.values[2]])]
    } else if row.rowid == 11 {
      next_rows += [ftsw.ContentRow(rowid: 30, values: [text_value("Renamed Eleven"), row.values[1], row.values[2]])]
    } else if row.rowid == 3 or row.rowid == 12 {
      ()
    } else {
      next_rows += [row]
    }
  }
  let updated = ftsw.write_rows(snapshot, "docs", next_rows, limits)?
  let _ = ref.execute("UPDATE docs SET body = NULL, tag = 'aa' WHERE rowid = 1")?
  let _ = ref.execute("UPDATE docs SET title = 'Café Replaced extra' WHERE rowid = 10")?
  let _ = ref.execute("UPDATE docs SET rowid = 30, title = 'Renamed Eleven' WHERE rowid = 11")?
  let _ = ref.execute("DELETE FROM docs WHERE rowid = 3")?
  let _ = ref.execute("DELETE FROM docs WHERE rowid = 12")?
  stats = check_list(stats, "updated rows", sqlite_row_keys(ref, select_sql)?, native_content_keys(updated, "docs", limits)?)

  let duplicate_rows = [ftsw.ContentRow(rowid: 2, values: [text_value("dup2"), text_value("x"), value.SqlNull]), ftsw.ContentRow(rowid: 2, values: [text_value("dup3"), text_value("y"), value.SqlNull])]
  match ftsw.write_rows(updated, "docs", duplicate_rows, limits) {
    Ok(_) => { stats = check_bool(stats, "write_rows duplicate rejected", true, false) },
    Err(failure.DbError.Constraint {..}) => { stats = check_bool(stats, "write_rows duplicate rejected", true, true) },
    Err(error) => { stats = check_bool(stats, "write_rows duplicate rejected", true, false); print f"write_rows duplicate unexpected error {error.message}" },
  }
  let updated_keys = native_content_keys(updated, "docs", limits)?
  match ftsw.write_rows(updated, "docs", [ftsw.ContentRow(rowid: 2, values: [text_value("only one")])], limits) {
    Ok(_) => { stats = check_bool(stats, "write_rows width rejected", true, false) },
    Err(failure.DbError.Sql {..}) => { stats = check_bool(stats, "write_rows width rejected", true, true) },
    Err(_) => { stats = check_bool(stats, "write_rows width rejected", true, false) },
  }
  stats = check_list(stats, "failed writes leave snapshot unchanged", updated_keys, native_content_keys(updated, "docs", limits)?)
  let updated_rebuilt = ftsw.command(updated, "docs", "rebuild", limits)?
  ftsw.integrity_check(updated_rebuilt, "docs", limits)?
  stats = check_list(stats, "rebuild keeps rows", sqlite_row_keys(ref, select_sql)?, native_content_keys(updated_rebuilt, "docs", limits)?)
  let updated_optimized = ftsw.command(updated_rebuilt, "docs", "optimize", limits)?
  ftsw.integrity_check(updated_optimized, "docs", limits)?
  stats = verify_snapshot(stats, "updated", updated_optimized, our_path, "docs", ref, queries, limits)?

  let cleared = ftsw.write_rows(updated_optimized, "docs", [], limits)?
  let _ = ref.execute("DELETE FROM docs")?
  stats = check_list(stats, "cleared rows", sqlite_row_keys(ref, select_sql)?, native_content_keys(cleared, "docs", limits)?)
  let reinsert = ftsw.insert_rows(cleared, "docs", [ftsw.RowInput(rowid: null, values: [text_value("fresh"), text_value("first again"), text_value("n")])], ast.ConflictDefault, limits)?
  let _ = ref.execute("INSERT INTO docs(title,body,tag) VALUES ('fresh','first again','n')")?
  stats = check_int(stats, "reinsert last_rowid", 1, reinsert.last_rowid ?? -1)
  stats = verify_snapshot(stats, "reinserted", reinsert.snapshot, our_path, "docs", ref, ["fresh", "first", "hello"], limits)?
  Ok(stats)
}



type TypedRow = {sql_values: Str, values: List[value.Value]}

proc scenario_types(stats_in: Stats, limits: transaction.Limits, ref_path: Path, our_path: Path) -> Result[Stats] {
  var stats = stats_in
  fresh_path(ref_path)?
  fresh_path(our_path)?
  let ref = sqlite.open(ref_path)?
  defer { ref.close() }
  let create_sql = "CREATE VIRTUAL TABLE typed USING fts5(v, tag UNINDEXED)"
  let _ = ref.execute(create_sql)?
  var snapshot = space.new_database(4096)?
  snapshot = create_from_sql(snapshot, create_sql, limits)?
  let typed_rows: List[TypedRow] = [
    TypedRow(sql_values: "42, 'int'", values: [value.SqlInt(42), text_value("int")]),
    TypedRow(sql_values: "1.5, 'real'", values: [value.SqlReal(1.5), text_value("real")]),
    TypedRow(sql_values: "1.0, 'real'", values: [value.SqlReal(1.0), text_value("real")]),
    TypedRow(sql_values: "-0.0, 'real'", values: [value.SqlReal(-0.0), text_value("real")]),
    TypedRow(sql_values: "1.0e+20, 'real'", values: [value.SqlReal(100000000000000000000.0), text_value("real")]),
    TypedRow(sql_values: "1.0e-06, 'real'", values: [value.SqlReal(0.000001), text_value("real")]),
    TypedRow(sql_values: "1.2345678901234567, 'real'", values: [value.SqlReal(1.2345678901234567), text_value("real")]),
    TypedRow(sql_values: "NULL, 'null'", values: [value.SqlNull, text_value("null")]),
    TypedRow(sql_values: "'', 'empty'", values: [text_value(""), text_value("empty")]),
    TypedRow(sql_values: "'x', 'x'", values: [text_value("x"), text_value("x")]),
    TypedRow(sql_values: "x'616263', 'blob'", values: [value.SqlBlob(bytes.from_ints([97, 98, 99])?), text_value("blob")]),
    TypedRow(sql_values: "x'fffe', 'badbytes'", values: [value.SqlBlob(bytes.from_ints([255, 254])?), text_value("badbytes")]),
    TypedRow(sql_values: "'Привет мир', 'cyrillic'", values: [text_value("Привет мир"), text_value("cyrillic")]),
    TypedRow(sql_values: "'Σίσυφος', 'greek'", values: [text_value("Σίσυφος"), text_value("greek")]),
    TypedRow(sql_values: "'Straße', 'sharp'", values: [text_value("Straße"), text_value("sharp")]),
    TypedRow(sql_values: "'İstanbul', 'dotted'", values: [text_value("İstanbul"), text_value("dotted")]),
    TypedRow(sql_values: "'naïve café', 'diac'", values: [text_value("naïve café"), text_value("diac")]),
  ]
  var inputs: List[ftsw.RowInput] = []
  for row in typed_rows {
    inputs += [ftsw.RowInput(rowid: null, values: row.values)]
    let _ = ref.execute("INSERT INTO typed(v, tag) VALUES (" + row.sql_values + ")")?
  }
  let inserted = ftsw.insert_rows(snapshot, "typed", inputs, ast.ConflictDefault, limits)?
  snapshot = inserted.snapshot
  stats = check_int(stats, "typed insert changes", typed_rows.len(), inserted.changes)
  stats = check_int(stats, "typed insert last_rowid", sqlite_single_int(ref, "SELECT last_insert_rowid()")?, inserted.last_rowid ?? -1)
  let queries: List[Str] = ["42", "1", "5", "20", "0", "abc", "def", "x", "int", "real", "привет", "Привет", "σίσυφος", "straße", "istanbul", "naive", "cafe"]
  stats = verify_snapshot(stats, "typed", snapshot, our_path, "typed", ref, queries, limits)?
  let rows_now = ftsw.content_rows(snapshot, "typed", limits)?
  var next_rows: List[ftsw.ContentRow] = []
  for row in rows_now {
    if row.rowid == 2 {
      next_rows += [ftsw.ContentRow(rowid: 2, values: [text_value("changed value"), text_value("updated")])]
    } else if row.rowid == 8 {
      next_rows += [ftsw.ContentRow(rowid: 8, values: [value.SqlNull, value.SqlNull])]
    } else {
      next_rows += [row]
    }
  }
  let updated = ftsw.write_rows(snapshot, "typed", next_rows, limits)?
  let _ = ref.execute("UPDATE typed SET v = 'changed value', tag = 'updated' WHERE rowid = 2")?
  let _ = ref.execute("UPDATE typed SET v = NULL, tag = NULL WHERE rowid = 8")?
  stats = verify_snapshot(stats, "typed updated", updated, our_path, "typed", ref, queries, limits)?
  Ok(stats)
}

proc build_input_db(path: Path, limits: transaction.Limits) -> Result[Unit] {
  fresh_path(path)?
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute("CREATE VIRTUAL TABLE t USING fts5(a, b UNINDEXED, tokenize='unicode61 remove_diacritics 2')")?
  let _ = db.execute("INSERT INTO t(t, rank) VALUES('pgsz', 64)")?
  let words = "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi chi psi omega alpha beta gamma delta epsilon"
  let _ = db.execute("INSERT INTO t(rowid, a, b) VALUES (0, '" + words + " row0', 'tag0')")?
  let _ = db.execute("INSERT INTO t(rowid, a, b) VALUES (2, '" + words + " row1', 'tag1')")?
  let _ = db.execute("INSERT INTO t(rowid, a, b) VALUES (4, '" + words + " row2', 'tag2')")?
  let _ = db.execute("INSERT INTO t(rowid, a, b) VALUES (6, '" + words + " café naïve row3', 'tag3')")?
  let _ = db.execute("INSERT INTO t(rowid, a, b) VALUES (8, '" + words + " row4', 'tag4')")?
  let _ = db.execute("INSERT INTO t(rowid, a, b) VALUES (10, '" + words + " row5', 'tag5')")?
  let _ = db.execute("UPDATE t SET a = 'changed αβγ alpha beta' WHERE rowid = 4")?
  let _ = db.execute("DELETE FROM t WHERE rowid = 2")?
  let _ = db.execute("INSERT INTO t VALUES ('fresh café alpha', 'last')")?
  Ok(())
}

proc scenario_sqlite_input(stats_in: Stats, limits: transaction.Limits, ref_path: Path, base_path: Path, our_path: Path) -> Result[Stats] {
  var stats = stats_in
  build_input_db(ref_path, limits)?
  build_input_db(base_path, limits)?
  let ref = sqlite.open(ref_path)?
  defer { ref.close() }
  let snapshot = source.open_quiescent(base_path)?
  let table = ftsw.open_table(snapshot, "t", limits)?
  stats = check_int(stats, "sqlite input pgsz", 64, table.pgsz)
  let queries: List[Str] = ["alpha", "gamma", "changed", "cafe", "café", "naive", "fresh", "row3", "αβγ", "zeta AND omega", "changed alpha"]
  stats = verify_snapshot(stats, "sqlite input", snapshot, our_path, "t", ref, queries, limits)?
  ftsw.integrity_check(snapshot, "t", limits)?
  let rows_now = ftsw.content_rows(snapshot, "t", limits)?
  var next_rows: List[ftsw.ContentRow] = []
  for row in rows_now {
    if row.rowid == 0 {
      ()
    } else if row.rowid == 4 {
      next_rows += [ftsw.ContentRow(rowid: 4, values: [text_value("changed again gamma"), text_value("tag2")])]
    } else {
      next_rows += [row]
    }
  }
  let updated = ftsw.write_rows(snapshot, "t", next_rows, limits)?
  let inserted = ftsw.insert_rows(updated, "t", [ftsw.RowInput(rowid: null, values: [text_value("new final alpha"), text_value("tail")])], ast.ConflictDefault, limits)?
  let changed = ftsw.command(inserted.snapshot, "t", "optimize", limits)?
  let _ = ref.execute("DELETE FROM t WHERE rowid = 0")?
  let _ = ref.execute("UPDATE t SET a = 'changed again gamma', b = 'tag2' WHERE rowid = 4")?
  let _ = ref.execute("INSERT INTO t VALUES ('new final alpha', 'tail')")?
  stats = check_int(stats, "sqlite input auto rowid", sqlite_single_int(ref, "SELECT last_insert_rowid()")?, inserted.last_rowid ?? -1)
  stats = verify_snapshot(stats, "sqlite input updated", changed, our_path, "t", ref, queries, limits)?
  materialize(changed, our_path)?
  let probe = sqlite.open(our_path)?
  let pgsz_rows = probe.query("SELECT v FROM t_config WHERE k = 'pgsz'")?
  let stored_pgsz = if pgsz_rows.rows.len() == 1 { cell_int(pgsz_rows.rows[0][0]) } else { -1 }
  stats = check_int(stats, "rebuilt config keeps pgsz", 64, stored_pgsz)
  probe.close()
  let rebuilt = ftsw.command(changed, "t", "rebuild", limits)?
  ftsw.integrity_check(rebuilt, "t", limits)?
  stats = verify_snapshot(stats, "sqlite input rebuilt", rebuilt, our_path, "t", ref, queries, limits)?
  Ok(stats)
}

proc refused_create(result: Result[cpage.Snapshot, failure.DbError], want_feature: Str) -> Bool {
  match result {
    Err(failure.DbError.Unsupported {feature, message}) => if want_feature == "" { false } else if want_feature == "*" { true } else { feature == want_feature or feature.starts_with(want_feature) },
    Err(failure.DbError.Sql {message}) => want_feature == "",
    else => false,
  }
}

proc scenario_refusals(stats_in: Stats, limits: transaction.Limits, scratch_path: Path, our_path: Path) -> Result[Stats] {
  var stats = stats_in
  let base = space.new_database(4096)?
  let cases: List[List[Str]] = [
    ["CREATE VIRTUAL TABLE x USING fts5(a, content='')", "fts5-contentless"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, content='ext')", "fts5-external-content"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, content_rowid='rowid')", "fts5-content-rowid"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, columnsize=0)", "fts5-columnsize"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, detail=none)", "fts5-detail"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, detail=columns)", "fts5-detail"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, prefix='2 3')", "fts5-prefix"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, tokenize='porter')", "fts5-tokenize"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, tokenize='ascii')", "fts5-tokenize"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, locale=1)", "fts5-locale"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, tokendata=1)", "fts5-tokendata"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, contentless_delete=1)", "fts5-contentless"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, insttoken=1)", "fts5-insttoken"],
    ["CREATE VIRTUAL TABLE x USING fts5(a, rank='bm25')", "fts5-rank"],
    ["CREATE VIRTUAL TABLE x USING fts5()", ""],
    ["CREATE VIRTUAL TABLE x USING fts5(a, a)", ""],
    ["CREATE VIRTUAL TABLE x USING fts5(rowid)", ""],
    ["CREATE VIRTUAL TABLE x USING fts5(rank)", ""],
    ["CREATE VIRTUAL TABLE x USING fts5(a, bogus=1)", ""],
    ["CREATE VIRTUAL TABLE x USING fts5(a, tokenize='unicode61 bogus')", ""],
    ["CREATE VIRTUAL TABLE x USING nosuch(a)", ""],
    ["CREATE TEMP VIRTUAL TABLE x USING fts5(a)", "temporary table"],
  ]
  for item in cases {
    let sql_text = item[0]
    let want_feature = item[1]
    let result = if want_feature == "" and sql_text.find("nosuch") != null {
      create_from_sql(base, sql_text, limits)
    } else {
      create_from_sql(base, sql_text, limits)
    }
    stats = check_bool(stats, "refused create [" + sql_text + "]", true, refused_create(result, want_feature))
  }
  let create_sql = "CREATE VIRTUAL TABLE docs USING fts5(title, body, tag UNINDEXED)"
  var snapshot = create_from_sql(base, create_sql, limits)?
  let inserted = ftsw.insert_rows(snapshot, "docs", [ftsw.RowInput(rowid: 1, values: [text_value("Hello"), text_value("quick brown fox"), text_value("a")]), ftsw.RowInput(rowid: 2, values: [text_value("Other"), text_value("lazy dog"), text_value("b")])], ast.ConflictDefault, limits)?
  snapshot = inserted.snapshot
  ftsw.integrity_check(snapshot, "docs", limits)?
  stats = check_bool(stats, "integrity check passes", true, true)
  match try { ftsw.command(snapshot, "docs", "bogus", limits)? } {
    Ok(_) => { stats = check_bool(stats, "bogus command rejected", true, false) },
    Err(failure.DbError.Sql {..}) => { stats = check_bool(stats, "bogus command rejected", true, true) },
    Err(_) => { stats = check_bool(stats, "bogus command rejected", true, false) },
  }
  match try { ftsw.command(snapshot, "docs", "delete-all", limits)? } {
    Ok(_) => { stats = check_bool(stats, "delete-all rejected", true, false) },
    Err(failure.DbError.Sql {..}) => { stats = check_bool(stats, "delete-all rejected", true, true) },
    Err(_) => { stats = check_bool(stats, "delete-all rejected", true, false) },
  }
  match try { ftsw.command(snapshot, "docs", "merge", limits)? } {
    Ok(_) => { stats = check_bool(stats, "merge refused by name", true, false) },
    Err(failure.DbError.Unsupported {feature, ..}) => { stats = check_bool(stats, "merge refused by name", true, feature == "fts5-command") },
    Err(_) => { stats = check_bool(stats, "merge refused by name", true, false) },
  }
  let same = ftsw.command(snapshot, "docs", "integrity-check", limits)?
  stats = check_list(stats, "integrity-check keeps rows", native_content_keys(snapshot, "docs", limits)?, native_content_keys(same, "docs", limits)?)

  let bad_docsize = record.encode([value.SqlNull, value.SqlBlob(bytes.from_ints([5])?)])?
  let docsize_root = ftsw.open_table(snapshot, "docs", limits)?
  let corrupt_docsize_snapshot = table_write.insert(snapshot, docsize_root.roots.docsize, 1, bad_docsize, limits)?
  stats = check_bool(stats, "integrity-check rejects corrupt docsize", true, check_error_corrupt(ftsw.integrity_check(corrupt_docsize_snapshot, "docs", limits)))
  let corrupt_avg_snapshot = table_write.insert(snapshot, docsize_root.roots.data, 1, record.encode([value.SqlNull, value.SqlBlob(bytes.from_ints([127])?)])?, limits)?
  stats = check_bool(stats, "integrity-check rejects corrupt averages", true, check_error_corrupt(ftsw.integrity_check(corrupt_avg_snapshot, "docs", limits)))
  let idx_keys = [ordering.KeyPart(collation: value.Binary, descending: false), ordering.KeyPart(collation: value.Binary, descending: false)]
  let corrupt_idx_snapshot = index_write.insert(snapshot, docsize_root.roots.idx, idx_keys, [value.SqlInt(1), value.SqlBlob(bytes.from_text("9")), value.SqlInt(2)], limits)?
  stats = check_bool(stats, "integrity-check rejects corrupt idx", true, check_error_corrupt(ftsw.integrity_check(corrupt_idx_snapshot, "docs", limits)))
  let corrupt_leaf_snapshot = table_write.delete(snapshot, docsize_root.roots.data, 137438953473, limits)?
  stats = check_bool(stats, "integrity-check rejects missing leaf", true, check_error_corrupt(ftsw.integrity_check(corrupt_leaf_snapshot, "docs", limits)))

  fresh_path(scratch_path)?
  let sec_db = sqlite.open(scratch_path)?
  let _ = sec_db.execute("CREATE VIRTUAL TABLE sec USING fts5(a)")?
  let _ = sec_db.execute("INSERT INTO sec VALUES ('hello')")?
  let _ = sec_db.execute("INSERT INTO sec(sec, rank) VALUES ('secure-delete', 1)")?
  sec_db.close()
  let sec_snap = source.open_quiescent(scratch_path)?
  match try { ftsw.open_table(sec_snap, "sec", limits)? } {
    Ok(_) => { stats = check_bool(stats, "secure-delete table refused", true, false) },
    Err(failure.DbError.Unsupported {feature, ..}) => { stats = check_bool(stats, "secure-delete table refused", true, feature == "fts5-secure-delete") },
    Err(_) => { stats = check_bool(stats, "secure-delete table refused", true, false) },
  }
  match try { ftsw.command(sec_snap, "sec", "rebuild", limits)? } {
    Ok(_) => { stats = check_bool(stats, "secure-delete command refused", true, false) },
    Err(failure.DbError.Unsupported {feature, ..}) => { stats = check_bool(stats, "secure-delete command refused", true, feature == "fts5-secure-delete") },
    Err(_) => { stats = check_bool(stats, "secure-delete command refused", true, false) },
  }

  let probe = check_list(Stats(comparisons: 0, mismatches: 0, reported: MAX_COMPARISONS_REPORT, negative_checks: 0), "negative control", ["expected"], ["deliberate"])
  let caught = if probe.mismatches == 1 and probe.comparisons == 1 { 1 } else { 0 }
  stats = Stats(comparisons: stats.comparisons, mismatches: stats.mismatches, reported: stats.reported, negative_checks: stats.negative_checks + caught)
  stats = check_int(stats, "negative control caught", 1, caught)
  Ok(stats)
}


type Draw = {value: Int, seed: Int}
type Pick = {text: Str, seed: Int}
type GenRow = {values: List[value.Value], seed: Int}

pure advance(seed: Int) -> Int {
  (seed * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(seed: Int, bound: Int) -> Draw {
  let next_seed = advance(seed)
  Draw(value: next_seed % bound, seed: next_seed)
}

proc pick_word(seed_in: Int, words: List[Str]) -> Pick {
  let draw = draw_below(seed_in, words.len())
  Pick(text: words[draw.value], seed: draw.seed)
}

proc gen_row(seed_in: Int, words: List[Str], label: Str) -> GenRow {
  var seed = seed_in
  let title_a = pick_word(seed, words)
  seed = title_a.seed
  let title_b = pick_word(seed, words)
  seed = title_b.seed
  let title = text_value(label + " " + title_a.text + " " + title_b.text)
  let count_draw = draw_below(seed, 3)
  seed = count_draw.seed
  var body_parts: List[Str] = []
  for i in range(count_draw.value + 2) {
    let picked = pick_word(seed, words)
    seed = picked.seed
    body_parts += [picked.text]
  }
  let body = text_value(body_parts.join(" "))
  let tag_draw = draw_below(seed, 3)
  seed = tag_draw.seed
  let tag = if tag_draw.value == 0 { value.SqlNull } else { text_value("tag" + body_parts[0]) }
  GenRow(values: [title, body, tag], seed: seed)
}

proc sql_values_list(values: List[value.Value]) -> Str {
  var parts: List[Str] = []
  for item in values {
    parts += [sql_literal(item)]
  }
  parts.join(", ")
}

proc scenario_random(stats_in: Stats, limits: transaction.Limits, ref_path: Path, our_path: Path) -> Result[Stats] {
  var stats = stats_in
  fresh_path(ref_path)?
  fresh_path(our_path)?
  let ref = sqlite.open(ref_path)?
  defer { ref.close() }
  let create_sql = "CREATE VIRTUAL TABLE rnd USING fts5(title, body, tag UNINDEXED, tokenize='unicode61 remove_diacritics 2')"
  let _ = ref.execute(create_sql)?
  var snapshot = space.new_database(4096)?
  snapshot = create_from_sql(snapshot, create_sql, limits)?
  materialize(snapshot, our_path)?
  let schema_probe = sqlite.open(our_path)?
  let schema_sql = "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY rowid"
  stats = check_list(stats, "random schema rows", sqlite_row_keys(ref, schema_sql)?, sqlite_row_keys(schema_probe, schema_sql)?)
  schema_probe.close()

  let words: List[Str] = ["alpha", "beta", "café", "naive", "quick", "brown", "fox", "gamma", "delta", "zeta"]
  let queries: List[Str] = ["alpha", "quick", "café", "cafe", "naive", "beta gamma", "ph*"]
  let select_sql = "SELECT rowid, * FROM rnd ORDER BY rowid"
  var seed = 20261225
  for step in range(32) {
    seed = advance(seed)
    let kind = seed % 10
    let rows = ftsw.content_rows(snapshot, "rnd", limits)?
    var handled = false
    if kind <= 2 or rows.len() == 0 {
      let generated = gen_row(seed, words, "auto" + f"{step}")
      seed = generated.seed
      let result = ftsw.insert_rows(snapshot, "rnd", [ftsw.RowInput(rowid: null, values: generated.values)], ast.ConflictDefault, limits)?
      snapshot = result.snapshot
      let _ = ref.execute("INSERT INTO rnd(title, body, tag) VALUES (" + sql_values_list(generated.values) + ")")?
      stats = check_int(stats, f"random step {step} auto rowid", sqlite_single_int(ref, "SELECT last_insert_rowid()")?, result.last_rowid ?? -1)
      handled = true
    } else if kind == 3 {
      let generated = gen_row(seed, words, "explicit" + f"{step}")
      seed = generated.seed
      let explicit = 1000 + step
      let result = ftsw.insert_rows(snapshot, "rnd", [ftsw.RowInput(rowid: explicit, values: generated.values)], ast.ConflictDefault, limits)?
      snapshot = result.snapshot
      let _ = ref.execute("INSERT INTO rnd(rowid, title, body, tag) VALUES (" + f"{explicit}" + ", " + sql_values_list(generated.values) + ")")?
      stats = check_int(stats, f"random step {step} explicit rowid", explicit, result.last_rowid ?? -1)
      handled = true
    } else if kind == 4 {
      let index_draw = draw_below(seed, rows.len())
      seed = index_draw.seed
      let target = rows[index_draw.value]
      let generated = gen_row(seed, words, "ignore" + f"{step}")
      seed = generated.seed
      let result = ftsw.insert_rows(snapshot, "rnd", [ftsw.RowInput(rowid: target.rowid, values: generated.values)], ast.ConflictIgnore, limits)?
      snapshot = result.snapshot
      let _ = ref.execute("INSERT OR IGNORE INTO rnd(rowid, title, body, tag) VALUES (" + f"{target.rowid}" + ", " + sql_values_list(generated.values) + ")")?
      stats = check_int(stats, f"random step {step} ignore changes", 0, result.changes)
      handled = true
    } else if kind == 5 {
      let index_draw = draw_below(seed, rows.len())
      seed = index_draw.seed
      let target = rows[index_draw.value]
      let generated = gen_row(seed, words, "replace" + f"{step}")
      seed = generated.seed
      let result = ftsw.insert_rows(snapshot, "rnd", [ftsw.RowInput(rowid: target.rowid, values: generated.values)], ast.ConflictReplace, limits)?
      snapshot = result.snapshot
      let _ = ref.execute("INSERT OR REPLACE INTO rnd(rowid, title, body, tag) VALUES (" + f"{target.rowid}" + ", " + sql_values_list(generated.values) + ")")?
      stats = check_int(stats, f"random step {step} replace last_rowid", target.rowid, result.last_rowid ?? -1)
      handled = true
    } else if kind == 6 {
      let index_draw = draw_below(seed, rows.len())
      seed = index_draw.seed
      let target = rows[index_draw.value]
      let generated = gen_row(seed, words, "update" + f"{step}")
      seed = generated.seed
      var next_rows: List[ftsw.ContentRow] = []
      for row in rows {
        if row.rowid == target.rowid {
          next_rows += [ftsw.ContentRow(rowid: row.rowid, values: generated.values)]
        } else {
          next_rows += [row]
        }
      }
      snapshot = ftsw.write_rows(snapshot, "rnd", next_rows, limits)?
      let _ = ref.execute("UPDATE rnd SET title = " + sql_literal(generated.values[0]) + ", body = " + sql_literal(generated.values[1]) + ", tag = " + sql_literal(generated.values[2]) + " WHERE rowid = " + f"{target.rowid}")?
      stats = check_int(stats, f"random step {step} update changes", 1, sqlite_single_int(ref, "SELECT changes()")?)
      handled = true
    } else if kind == 7 {
      let index_draw = draw_below(seed, rows.len())
      seed = index_draw.seed
      let target = rows[index_draw.value]
      var next_rows: List[ftsw.ContentRow] = []
      for row in rows {
        if row.rowid != target.rowid {
          next_rows += [row]
        }
      }
      snapshot = ftsw.write_rows(snapshot, "rnd", next_rows, limits)?
      let _ = ref.execute("DELETE FROM rnd WHERE rowid = " + f"{target.rowid}")?
      stats = check_int(stats, f"random step {step} delete changes", 1, sqlite_single_int(ref, "SELECT changes()")?)
      handled = true
    } else if kind == 8 {
      if step % 2 == 0 {
        snapshot = ftsw.command(snapshot, "rnd", "rebuild", limits)?
        let _ = ref.execute("INSERT INTO rnd(rnd) VALUES ('rebuild')")?
      } else {
        snapshot = ftsw.command(snapshot, "rnd", "optimize", limits)?
        let _ = ref.execute("INSERT INTO rnd(rnd) VALUES ('optimize')")?
      }
      ftsw.integrity_check(snapshot, "rnd", limits)?
      handled = true
    } else {
      ftsw.integrity_check(snapshot, "rnd", limits)?
      let _ = ref.execute("INSERT INTO rnd(rnd) VALUES ('integrity-check')")?
      handled = true
    }
    if !handled {
      return Err(failure.DbError.Misuse(message: "random operation was not handled"))
    }
    stats = check_list(stats, f"random step {step} content", sqlite_row_keys(ref, select_sql)?, native_content_keys(snapshot, "rnd", limits)?)
    if step % 4 == 3 or step == 31 {
      stats = verify_snapshot(stats, f"random step {step}", snapshot, our_path, "rnd", ref, queries, limits)?
    }
  }
  Ok(stats)
}

proc scenario_options(stats_in: Stats, limits: transaction.Limits, ref_path: Path, our_path: Path) -> Result[Stats] {
  var stats = stats_in
  fresh_path(ref_path)?
  fresh_path(our_path)?
  let ref = sqlite.open(ref_path)?
  defer { ref.close() }
  let create_sqls: List[Str] = [
    "CREATE VIRTUAL TABLE d0 USING fts5(x, tokenize='unicode61 remove_diacritics 0')",
    "CREATE VIRTUAL TABLE d1 USING fts5(x, tokenize='unicode61 remove_diacritics 1')",
    "CREATE VIRTUAL TABLE d2 USING fts5(x, tokenize='unicode61 remove_diacritics 2')",
    "CREATE VIRTUAL TABLE hyphen USING fts5(x, tokenize='unicode61 tokenchars ''-''')",
    "CREATE VIRTUAL TABLE IF NOT EXISTS main.\"ratio table\" USING fts5(x, tokenize = 'unicode61 remove_diacritics 2')",
  ]
  var snapshot = space.new_database(4096)?
  for create_sql in create_sqls {
    let _ = ref.execute(create_sql)?
    snapshot = create_from_sql(snapshot, create_sql, limits)?
  }
  materialize(snapshot, our_path)?
  let schema_probe = sqlite.open(our_path)?
  let schema_sql = "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY rowid"
  stats = check_list(stats, "options schema rows", sqlite_row_keys(ref, schema_sql)?, sqlite_row_keys(schema_probe, schema_sql)?)
  schema_probe.close()

  let diac_docs: List[Str] = ["Café naïve résumé", "Cafe naive resume", "ậ nặng", "coöperate façade"]
  for table_name in ["d0", "d1", "d2"] {
    var inputs: List[ftsw.RowInput] = []
    for doc in diac_docs {
      inputs += [ftsw.RowInput(rowid: null, values: [text_value(doc)])]
      let _ = ref.execute("INSERT INTO " + table_name + " VALUES (" + sql_quote_text(doc) + ")")?
    }
    let result = ftsw.insert_rows(snapshot, table_name, inputs, ast.ConflictDefault, limits)?
    snapshot = result.snapshot
    stats = check_int(stats, table_name + " insert changes", diac_docs.len(), result.changes)
  }
  let hyphen_docs: List[Str] = ["well-known thing", "foo bar", "well known"]
  var hyphen_inputs: List[ftsw.RowInput] = []
  for doc in hyphen_docs {
    hyphen_inputs += [ftsw.RowInput(rowid: null, values: [text_value(doc)])]
    let _ = ref.execute("INSERT INTO hyphen VALUES (" + sql_quote_text(doc) + ")")?
  }
  let hyphen_result = ftsw.insert_rows(snapshot, "hyphen", hyphen_inputs, ast.ConflictDefault, limits)?
  snapshot = hyphen_result.snapshot
  stats = verify_snapshot(stats, "diac0", snapshot, our_path, "d0", ref, ["café", "cafe", "naive", "resume"], limits)?
  stats = verify_snapshot(stats, "diac1", snapshot, our_path, "d1", ref, ["café", "cafe", "naive", "resume", "a", "ậ"], limits)?
  stats = verify_snapshot(stats, "diac2", snapshot, our_path, "d2", ref, ["a", "nang", "naive", "café"], limits)?
  stats = verify_snapshot(stats, "hyphen", snapshot, our_path, "hyphen", ref, ["well", "known", "\"well-known\"", "thing", "foo bar"], limits)?
  Ok(stats)
}


proc scenario_negative(stats_in: Stats, limits: transaction.Limits, ref_path: Path, our_path: Path) -> Result[Stats] {
  var stats = stats_in
  fresh_path(ref_path)?
  fresh_path(our_path)?
  let ref = sqlite.open(ref_path)?
  defer { ref.close() }
  let create_sql = "CREATE VIRTUAL TABLE rb USING fts5(a, b UNINDEXED)"
  let _ = ref.execute(create_sql)?
  var snapshot = space.new_database(4096)?
  snapshot = create_from_sql(snapshot, create_sql, limits)?
  let explicit_inputs: List[ftsw.RowInput] = [
    ftsw.RowInput(rowid: 0, values: [text_value("zero token"), text_value("z0")]),
    ftsw.RowInput(rowid: -5, values: [text_value("negative token"), text_value("zneg")]),
    ftsw.RowInput(rowid: 3, values: [text_value("third token"), text_value("z3")]),
  ]
  let explicit = ftsw.insert_rows(snapshot, "rb", explicit_inputs, ast.ConflictDefault, limits)?
  snapshot = explicit.snapshot
  let _ = ref.execute("INSERT INTO rb(rowid, a, b) VALUES (0, 'zero token', 'z0'), (-5, 'negative token', 'zneg'), (3, 'third token', 'z3')")?
  let auto = ftsw.insert_rows(snapshot, "rb", [ftsw.RowInput(rowid: null, values: [text_value("auto token"), text_value("zauto")])], ast.ConflictDefault, limits)?
  snapshot = auto.snapshot
  let _ = ref.execute("INSERT INTO rb(a, b) VALUES ('auto token', 'zauto')")?
  stats = check_int(stats, "negative auto rowid", sqlite_single_int(ref, "SELECT last_insert_rowid()")?, auto.last_rowid ?? -1)
  snapshot = ftsw.command(snapshot, "rb", "rebuild", limits)?
  let _ = ref.execute("INSERT INTO rb(rb) VALUES ('rebuild')")?
  let queries: List[Str] = ["zero", "negative", "token", "third", "auto", "\"zero token\""]
  stats = verify_snapshot(stats, "negative rebuild", snapshot, our_path, "rb", ref, queries, limits)?
  let rows_now = ftsw.content_rows(snapshot, "rb", limits)?
  var next_rows: List[ftsw.ContentRow] = []
  for row in rows_now {
    if row.rowid == 0 or row.rowid == -5 {
      next_rows += [ftsw.ContentRow(rowid: row.rowid, values: [text_value("changed"), text_value("cb")])]
    } else {
      next_rows += [row]
    }
  }
  snapshot = ftsw.write_rows(snapshot, "rb", next_rows, limits)?
  let _ = ref.execute("UPDATE rb SET a = 'changed', b = 'cb' WHERE rowid IN (0, -5)")?
  snapshot = ftsw.command(snapshot, "rb", "rebuild", limits)?
  let _ = ref.execute("INSERT INTO rb(rb) VALUES ('rebuild')")?
  stats = verify_snapshot(stats, "negative updated", snapshot, our_path, "rb", ref, queries, limits)?
  let rows_mid = ftsw.content_rows(snapshot, "rb", limits)?
  var kept: List[ftsw.ContentRow] = []
  for row in rows_mid {
    if row.rowid != 4 {
      kept += [row]
    }
  }
  snapshot = ftsw.write_rows(snapshot, "rb", kept, limits)?
  let _ = ref.execute("DELETE FROM rb WHERE rowid = 4")?
  snapshot = ftsw.command(snapshot, "rb", "rebuild", limits)?
  let _ = ref.execute("INSERT INTO rb(rb) VALUES ('rebuild')")?
  stats = verify_snapshot(stats, "negative deleted", snapshot, our_path, "rb", ref, queries, limits)?
  Ok(stats)
}

proc main() {
  let limits = lim()
  var stats = zero_stats()
  stats = scenario_fresh(stats, limits, p".work/tmp/fts_write_ref_docs.db", p".work/tmp/fts_write_our_docs.db")?
  stats = scenario_types(stats, limits, p".work/tmp/fts_write_ref_typed.db", p".work/tmp/fts_write_our_typed.db")?
  stats = scenario_sqlite_input(stats, limits, p".work/tmp/fts_write_ref_input.db", p".work/tmp/fts_write_base_input.db", p".work/tmp/fts_write_our_input.db")?
  stats = scenario_refusals(stats, limits, p".work/tmp/fts_write_secure.db", p".work/tmp/fts_write_scratch.db")?
  stats = scenario_options(stats, limits, p".work/tmp/fts_write_ref_options.db", p".work/tmp/fts_write_our_options.db")?
  stats = scenario_negative(stats, limits, p".work/tmp/fts_write_ref_negative.db", p".work/tmp/fts_write_our_negative.db")?
  stats = scenario_random(stats, limits, p".work/tmp/fts_write_ref_random.db", p".work/tmp/fts_write_our_random.db")?
  print f"total: comparisons={stats.comparisons} mismatches={stats.mismatches} negative_checks={stats.negative_checks}"
  assert stats.comparisons > 0, "zero comparisons"
  assert stats.mismatches == 0, f"{stats.mismatches} mismatches"
  assert stats.negative_checks > 0, "no negative control"
  print "WRITE REFERENCE PASSED"
}
