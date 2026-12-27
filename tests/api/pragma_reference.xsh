##! Reference comparison of PRAGMA handling with SQLite 3.54.1 over in-memory connections: every required pragma's reads, writes, result columns and conversions, auto_vacuum and incremental_vacuum, locking_mode, transaction rules, table_info and table_xinfo including views, integrity_check, quick_check and foreign_key_check, the pragma table-valued functions, read-only and query_only refusals, unsupported and unknown names, a seeded random roundtrip sequence and a negative control.

use src.api.engine as engine
use src.api.pragma as pragma
use src.catalog.catalog
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use src.storage.integrity
use src.storage.tree.source
use sqlite

type Stats = {cases: Int, comparisons: Int, mismatches: Int, reported: Int, refusals: Int, negative_checks: Int}
type Outcome = {ok: Bool, code: Int, message: Str, columns: List[Str], rows: List[List[Str]]}
type NativeOutcome = {outcome: Outcome, state: pragma.State}
type PairResult = {stats: Stats, state: pragma.State}
type PragmaCase = {label: Str, sql: Str}
type ScopeCase = {sql: Str, limit: Int}
type RandomKind = {name: Str, values: List[Str]}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_stats() -> Stats {
  Stats(cases: 0, comparisons: 0, mismatches: 0, reported: 0, refusals: 0, negative_checks: 0)
}

proc note_case(stats_in: Stats) -> Stats {
  Stats(cases: stats_in.cases + 1, comparisons: stats_in.comparisons, mismatches: stats_in.mismatches, reported: stats_in.reported, refusals: stats_in.refusals, negative_checks: stats_in.negative_checks)
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = Stats(cases: stats_in.cases, comparisons: stats_in.comparisons + 1, mismatches: stats_in.mismatches, reported: stats_in.reported, refusals: stats_in.refusals, negative_checks: stats_in.negative_checks)
  if !ok {
    stats.mismatches += 1
    if stats.reported < 32 {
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

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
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

proc cell_key(cell) -> Str {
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

pure native_message(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Sql {message} => message,
    failure.DbError.Unsupported {message, ..} => message,
    failure.DbError.Constraint {message, ..} => message,
    failure.DbError.Mismatch {message} => message,
    failure.DbError.Full {message} => message,
    failure.DbError.Corrupt {message, ..} => message,
    failure.DbError.Misuse {message} => message,
    failure.DbError.ReadOnly {message} => message,
    failure.DbError.Range {message} => message,
    failure.DbError.ResourceLimit {message, ..} => message,
    else => "other error",
  }
}

pure native_error_outcome(error: failure.DbError) -> Outcome {
  Outcome(ok: false, code: failure.result_code(error).primary, message: native_message(error), columns: [], rows: [])
}

pure oracle_error_outcome(text_in: Str) -> Outcome {
  let marker = "Error code "
  let at = text_in.find(marker)
  if at == null {
    return Outcome(ok: false, code: 0, message: text_in, columns: [], rows: [])
  }
  let rest = text_in.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let colon = rest.find(":")
  var code = 0
  if colon != null {
    code = rest.byte_slice(offset: 0, length: colon ?? 0).parse_int() ?? 0
  }
  var tail = if colon != null { rest.byte_slice(offset: (colon ?? 0) + 1) } else { rest }
  if tail.starts_with(" ") { tail = tail.byte_slice(offset: 1) }
  let sep = tail.find(": ")
  if sep != null {
    tail = tail.byte_slice(offset: (sep ?? 0) + 2)
  }
  Outcome(ok: false, code: code, message: tail, columns: [], rows: [])
}

proc oracle_run(odb, sql: Str) -> Result[Outcome] {
  match odb.query(sql) {
    Ok(answer) => {
      var rows: List[List[Str]] = []
      for row in answer.rows {
        var cells: List[Str] = []
        for item in row {
          cells += [cell_key(item)]
        }
        rows += [cells]
      }
      let columns = answer.columns
      Ok(Outcome(ok: true, code: 0, message: "", columns: columns, rows: rows))
    },
    Err(error) => {
      let message = error.message
      if message.find("query requires a statement with result columns") != null {
        match odb.execute(sql) {
          Ok(_) => Ok(Outcome(ok: true, code: 0, message: "", columns: [], rows: [])),
          Err(execute_error) => Ok(oracle_error_outcome(execute_error.message)),
        }
      } else {
        Ok(oracle_error_outcome(message))
      }
    },
  }
}

proc row_keys(row: List[value.Value]) -> List[Str] {
  var cells: List[Str] = []
  for item in row {
    cells += [value_key(item)]
  }
  cells
}

proc collect_rows(rows_stream: Stream[List[value.Value]]) -> Result[List[List[Str]]] {
  var rows: List[List[Str]] = []
  for row in rows_stream {
    rows += [row_keys(row)]
  }
  Ok(rows)
}

proc native_parsed(state: pragma.State, parsed: ast.Parsed, parameters: List[value.Value]) -> Result[NativeOutcome] {
  match parsed.statement {
    ast.RunPragma(item) => {
      match pragma.execute(state, item) {
        Err(error) => Ok(NativeOutcome(outcome: native_error_outcome(error), state: state)),
        Ok(run_value) => {
          let collected = collect_rows(run_value.cursor.rows)?
          let columns = run_value.cursor.columns
          let outcome = Outcome(ok: true, code: 0, message: "", columns: columns, rows: collected)
          Ok(NativeOutcome(outcome: outcome, state: run_value.state))
        },
      }
    },
    else => {
      match engine.execute(state.connection, parsed, parameters) {
        Err(error) => Ok(NativeOutcome(outcome: native_error_outcome(error), state: state)),
        Ok(execution) => {
          let collected = collect_rows(execution.cursor.rows)?
          let columns = execution.cursor.columns
          var next = state
          next.connection = execution.connection
          let outcome = Outcome(ok: true, code: 0, message: "", columns: columns, rows: collected)
          Ok(NativeOutcome(outcome: outcome, state: next))
        },
      }
    },
  }
}

proc native_sql(state: pragma.State, sql: Str) -> Result[NativeOutcome] {
  let maybe = parser.parse_next(sql, limits())?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "empty test statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  native_parsed(state, parsed, [])
}

proc compare_outcomes(stats_in: Stats, label: Str, expected: Outcome, actual: Outcome) -> Stats {
  var stats = note_case(stats_in)
  stats = note_bool(stats, label + " ok", expected.ok == actual.ok, f"ok={expected.ok} code={expected.code} msg={expected.message}", f"ok={actual.ok} code={actual.code} msg={actual.message}")
  if expected.ok and actual.ok {
    stats = check_int(stats, label + " column count", expected.columns.len(), actual.columns.len())
    let count = if expected.columns.len() < actual.columns.len() { expected.columns.len() } else { actual.columns.len() }
    for index in range(count) {
      stats = check_text(stats, f"{label} column {index}", expected.columns[index], actual.columns[index])
    }
    stats = check_int(stats, label + " row count", expected.rows.len(), actual.rows.len())
    let row_count = if expected.rows.len() < actual.rows.len() { expected.rows.len() } else { actual.rows.len() }
    var row_index = 0
    while row_index < row_count {
      let left = expected.rows[row_index]
      let right = actual.rows[row_index]
      stats = check_int(stats, f"{label} row {row_index} width", left.len(), right.len())
      let width = if left.len() < right.len() { left.len() } else { right.len() }
      var column_index = 0
      while column_index < width {
        stats = check_text(stats, f"{label} cell {row_index},{column_index}", left[column_index], right[column_index])
        column_index += 1
      }
      row_index += 1
    }
  } else if !expected.ok and !actual.ok {
    stats = check_int(stats, label + " error code", expected.code, actual.code)
    stats = check_text(stats, label + " error message", expected.message, actual.message)
  }
  stats
}

pure row_signatures(rows: List[List[Str]]) -> List[Str] {
  var signatures: List[Str] = []
  for row in rows {
    signatures += [row.join("\t")]
  }
  signatures |> sort()
}

proc compare_outcomes_unordered(stats_in: Stats, label: Str, expected: Outcome, actual: Outcome) -> Stats {
  var stats = note_case(stats_in)
  stats = note_bool(stats, label + " ok", expected.ok == actual.ok, f"ok={expected.ok} code={expected.code} msg={expected.message}", f"ok={actual.ok} code={actual.code} msg={actual.message}")
  if expected.ok and actual.ok {
    stats = check_int(stats, label + " column count", expected.columns.len(), actual.columns.len())
    let count = if expected.columns.len() < actual.columns.len() { expected.columns.len() } else { actual.columns.len() }
    for index in range(count) {
      stats = check_text(stats, f"{label} column {index}", expected.columns[index], actual.columns[index])
    }
    stats = check_int(stats, label + " row count", expected.rows.len(), actual.rows.len())
    let left_rows = row_signatures(expected.rows)
    let right_rows = row_signatures(actual.rows)
    let row_count = if left_rows.len() < right_rows.len() { left_rows.len() } else { right_rows.len() }
    for index in range(row_count) {
      stats = check_text(stats, f"{label} row {index}", left_rows[index], right_rows[index])
    }
  } else if !expected.ok and !actual.ok {
    stats = check_int(stats, label + " error code", expected.code, actual.code)
    stats = check_text(stats, label + " error message", expected.message, actual.message)
  }
  stats
}

proc run_pair(stats_in: Stats, state: pragma.State, odb, label: Str, sql: Str) -> Result[PairResult] {
  let expected = oracle_run(odb, sql)?
  let native = native_sql(state, sql)?
  let stats = if sql.starts_with("PRAGMA foreign_key_check") {
    compare_outcomes_unordered(stats_in, label, expected, native.outcome)
  } else {
    compare_outcomes(stats_in, label, expected, native.outcome)
  }
  Ok(PairResult(stats: stats, state: native.state))
}

proc run_sequence(stats_in: Stats, state_in: pragma.State, odb, prefix: Str, cases: List[PragmaCase]) -> Result[PairResult] {
  var stats = stats_in
  var state = state_in
  var index = 0
  for item in cases {
    let result = run_pair(stats, state, odb, f"{prefix}.{index}.{item.label}", item.sql)?
    stats = result.stats
    state = result.state
    index += 1
  }
  Ok(PairResult(stats: stats, state: state))
}

proc run_sqls(stats_in: Stats, state_in: pragma.State, odb, prefix: Str, sqls: List[Str]) -> Result[PairResult] {
  var cases: List[PragmaCase] = []
  var index = 0
  for sql in sqls {
    cases += [PragmaCase(label: f"{index}", sql: sql)]
    index += 1
  }
  run_sequence(stats_in, state_in, odb, prefix, cases)
}

proc fresh_state() -> Result[pragma.State] {
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  connection.foreign_keys = true
  Ok(pragma.initial(connection))
}

proc scenario_defaults(stats_in: Stats) -> Result[Stats] {
  var stats = stats_in
  let odb = sqlite.memory()?
  let state = fresh_state()?
  let sqls = [
    "PRAGMA busy_timeout = 0",
    "PRAGMA application_id",
    "PRAGMA auto_vacuum",
    "PRAGMA busy_timeout",
    "PRAGMA cache_size",
    "PRAGMA foreign_keys",
    "PRAGMA ignore_check_constraints",
    "PRAGMA legacy_alter_table",
    "PRAGMA locking_mode",
    "PRAGMA max_page_count",
    "PRAGMA page_count",
    "PRAGMA page_size",
    "PRAGMA synchronous",
    "PRAGMA trusted_schema",
    "PRAGMA user_version",
    "PRAGMA wal_autocheckpoint",
    "PRAGMA journal_mode",
    "PRAGMA journal_size_limit",
    "PRAGMA mmap_size",
    "PRAGMA temp_store",
    "PRAGMA query_only",
    "PRAGMA optimize",
    "PRAGMA integrity_check",
    "PRAGMA quick_check",
    "PRAGMA foreign_key_check",
    "PRAGMA table_info(pa_absent)",
    "PRAGMA encoding",
    "PRAGMA bogus",
    "PRAGMA bogus = 5",
    "PRAGMA bogus(1)",
    "PRAGMA totally_unknown = 3",
    "PRAGMA main.page_count",
    "PRAGMA MAIN.page_size",
    "PRAGMA nosuchdb.page_count",
  ]
  let result = run_sqls(stats, state, odb, "defaults", sqls)?
  stats = result.stats
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_roundtrips(stats_in: Stats) -> Result[Stats] {
  var stats = stats_in
  let odb = sqlite.memory()?
  var state = fresh_state()?
  let sqls = [
    "PRAGMA busy_timeout = 0",
    "PRAGMA application_id = 7",
    "PRAGMA application_id",
    "PRAGMA application_id = 0",
    "PRAGMA application_id",
    "PRAGMA application_id = -1",
    "PRAGMA application_id",
    "PRAGMA application_id = 4294967295",
    "PRAGMA application_id",
    "PRAGMA application_id = 2147483647",
    "PRAGMA application_id",
    "PRAGMA application_id = abc",
    "PRAGMA application_id",
    "PRAGMA user_version = 1",
    "PRAGMA user_version",
    "PRAGMA user_version = 42",
    "PRAGMA user_version",
    "PRAGMA user_version = 0",
    "PRAGMA user_version",
    "PRAGMA user_version = -1",
    "PRAGMA user_version",
    "PRAGMA user_version = 2147483647",
    "PRAGMA user_version",
    "PRAGMA user_version = -2147483648",
    "PRAGMA user_version",
    "PRAGMA user_version = 5000000000",
    "PRAGMA user_version",
    "PRAGMA user_version = abc",
    "PRAGMA user_version",
    "PRAGMA busy_timeout = 1000",
    "PRAGMA busy_timeout",
    "PRAGMA busy_timeout = 5000",
    "PRAGMA busy_timeout",
    "PRAGMA busy_timeout = 0",
    "PRAGMA busy_timeout",
    "PRAGMA busy_timeout = -5",
    "PRAGMA busy_timeout",
    "PRAGMA busy_timeout = 1000",
    "PRAGMA busy_timeout = 9999999999",
    "PRAGMA busy_timeout",
    "PRAGMA busy_timeout = 1000",
    "PRAGMA busy_timeout = abc",
    "PRAGMA busy_timeout",
    "PRAGMA cache_size = -65536",
    "PRAGMA cache_size",
    "PRAGMA cache_size = 2000",
    "PRAGMA cache_size",
    "PRAGMA cache_size = -2000",
    "PRAGMA cache_size",
    "PRAGMA cache_size = 0",
    "PRAGMA cache_size",
    "PRAGMA cache_size = 4294967296",
    "PRAGMA cache_size",
    "PRAGMA cache_size = abc",
    "PRAGMA cache_size",
    "PRAGMA foreign_keys = OFF",
    "PRAGMA foreign_keys",
    "PRAGMA foreign_keys = ON",
    "PRAGMA foreign_keys",
    "PRAGMA foreign_keys = 2",
    "PRAGMA foreign_keys",
    "PRAGMA foreign_keys = ABC",
    "PRAGMA foreign_keys",
    "PRAGMA foreign_keys = TRUE",
    "PRAGMA foreign_keys",
    "PRAGMA foreign_keys = FALSE",
    "PRAGMA foreign_keys",
    "PRAGMA foreign_keys = ON",
    "PRAGMA ignore_check_constraints = ON",
    "PRAGMA ignore_check_constraints",
    "PRAGMA ignore_check_constraints = 0",
    "PRAGMA ignore_check_constraints",
    "PRAGMA ignore_check_constraints = ABC",
    "PRAGMA ignore_check_constraints",
    "PRAGMA ignore_check_constraints = OFF",
    "PRAGMA ignore_check_constraints",
    "PRAGMA legacy_alter_table = ON",
    "PRAGMA legacy_alter_table",
    "PRAGMA legacy_alter_table = 2",
    "PRAGMA legacy_alter_table",
    "PRAGMA legacy_alter_table = OFF",
    "PRAGMA legacy_alter_table",
    "PRAGMA trusted_schema = OFF",
    "PRAGMA trusted_schema",
    "PRAGMA trusted_schema = ON",
    "PRAGMA trusted_schema",
    "PRAGMA trusted_schema = 2",
    "PRAGMA trusted_schema",
    "PRAGMA trusted_schema = ABC",
    "PRAGMA trusted_schema",
    "PRAGMA trusted_schema = ON",
    "PRAGMA locking_mode",
    "PRAGMA locking_mode = EXCLUSIVE",
    "PRAGMA locking_mode",
    "PRAGMA locking_mode = EXCLUSIVE",
    "PRAGMA locking_mode = NORMAL",
    "PRAGMA locking_mode",
    "PRAGMA locking_mode = NORMAL",
    "PRAGMA locking_mode = XYZ",
    "PRAGMA locking_mode",
    "PRAGMA max_page_count",
    "PRAGMA max_page_count = 1000",
    "PRAGMA max_page_count",
    "PRAGMA max_page_count = 1000",
    "PRAGMA max_page_count = 4294967294",
    "PRAGMA max_page_count",
    "PRAGMA max_page_count = 0",
    "PRAGMA max_page_count",
    "PRAGMA max_page_count = -5",
    "PRAGMA max_page_count",
    "PRAGMA max_page_count = 1",
    "PRAGMA max_page_count",
    "PRAGMA max_page_count = 4294967294",
    "PRAGMA page_size = 4096",
    "PRAGMA page_size",
    "PRAGMA synchronous = OFF",
    "PRAGMA synchronous",
    "PRAGMA synchronous = NORMAL",
    "PRAGMA synchronous",
    "PRAGMA synchronous = FULL",
    "PRAGMA synchronous",
    "PRAGMA synchronous = EXTRA",
    "PRAGMA synchronous",
    "PRAGMA synchronous = 0",
    "PRAGMA synchronous",
    "PRAGMA synchronous = 4",
    "PRAGMA synchronous",
    "PRAGMA synchronous = 7",
    "PRAGMA synchronous",
    "PRAGMA synchronous = -1",
    "PRAGMA synchronous",
    "PRAGMA synchronous = ABC",
    "PRAGMA synchronous",
    "PRAGMA synchronous = FULL",
    "PRAGMA journal_size_limit",
    "PRAGMA journal_size_limit = 1000",
    "PRAGMA journal_size_limit",
    "PRAGMA journal_size_limit = -5",
    "PRAGMA journal_size_limit",
    "PRAGMA journal_size_limit = 0",
    "PRAGMA journal_size_limit",
    "PRAGMA journal_size_limit = 2147483648",
    "PRAGMA journal_size_limit",
    "PRAGMA journal_size_limit = abc",
    "PRAGMA journal_size_limit",
    "PRAGMA wal_autocheckpoint",
    "PRAGMA wal_autocheckpoint = 0",
    "PRAGMA wal_autocheckpoint",
    "PRAGMA wal_autocheckpoint = 1000",
    "PRAGMA wal_autocheckpoint",
    "PRAGMA wal_autocheckpoint = -1",
    "PRAGMA wal_autocheckpoint",
    "PRAGMA wal_autocheckpoint = 4294967296",
    "PRAGMA wal_autocheckpoint",
    "PRAGMA wal_autocheckpoint = 2147483647",
    "PRAGMA wal_autocheckpoint",
    "PRAGMA wal_autocheckpoint = abc",
    "PRAGMA wal_autocheckpoint",
    "PRAGMA temp_store = MEMORY",
    "PRAGMA temp_store",
    "PRAGMA temp_store = FILE",
    "PRAGMA temp_store",
    "PRAGMA temp_store = DEFAULT",
    "PRAGMA temp_store",
    "PRAGMA temp_store = 3",
    "PRAGMA temp_store",
    "PRAGMA temp_store = 2",
    "PRAGMA temp_store",
    "PRAGMA temp_store = abc",
    "PRAGMA temp_store",
    "PRAGMA journal_mode",
    "PRAGMA journal_mode = DELETE",
    "PRAGMA journal_mode",
    "PRAGMA journal_mode = TRUNCATE",
    "PRAGMA journal_mode = PERSIST",
    "PRAGMA journal_mode = WAL",
    "PRAGMA journal_mode",
    "PRAGMA journal_mode = OFF",
    "PRAGMA journal_mode",
    "PRAGMA journal_mode = DELETE",
    "PRAGMA journal_mode = WAL",
    "PRAGMA journal_mode",
    "PRAGMA journal_mode = MEMORY",
    "PRAGMA journal_mode",
    "PRAGMA journal_mode = mem",
    "PRAGMA journal_mode = XYZ",
    "PRAGMA journal_mode",
    "PRAGMA mmap_size",
    "PRAGMA mmap_size = 1000000",
    "PRAGMA mmap_size",
    "PRAGMA wal_checkpoint",
    "PRAGMA wal_checkpoint(PASSIVE)",
    "PRAGMA wal_checkpoint(TRUNCATE)",
    "PRAGMA wal_checkpoint(XYZ)",
    "PRAGMA optimize",
    "PRAGMA encoding",
    "PRAGMA encoding = 'UTF-8'",
    "PRAGMA encoding",
    "PRAGMA encoding = 'utf8'",
    "PRAGMA encoding",
    "PRAGMA journal_size_limit = 0x10",
    "PRAGMA journal_size_limit",
    "PRAGMA max_page_count = 0x10",
    "PRAGMA max_page_count",
    "PRAGMA max_page_count = 4294967294",
    "PRAGMA cache_size = 1.5",
    "PRAGMA cache_size",
    "PRAGMA cache_size = -2000",
    "PRAGMA query_only = ON",
    "PRAGMA query_only",
    "PRAGMA user_version = 5",
    "PRAGMA application_id = 6",
    "PRAGMA incremental_vacuum",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA query_only = OFF",
    "PRAGMA query_only",
  ]
  let result = run_sqls(stats, state, odb, "roundtrips", sqls)?
  stats = result.stats
  state = result.state
  let tx = [
    "BEGIN",
    "PRAGMA foreign_keys = OFF",
    "PRAGMA foreign_keys",
    "PRAGMA foreign_keys = ON",
    "PRAGMA synchronous = OFF",
    "PRAGMA synchronous",
    "COMMIT",
    "PRAGMA synchronous",
  ]
  let result_tx = run_sqls(stats, state, odb, "txn", tx)?
  stats = result_tx.stats
  let _ = odb.close()?
  Ok(stats)
}

proc outcomes_match(expected: Outcome, actual: Outcome) -> Bool {
  if expected.ok != actual.ok { return false }
  if !expected.ok {
    return expected.code == actual.code and expected.message == actual.message
  }
  if expected.columns != actual.columns { return false }
  if expected.rows.len() != actual.rows.len() { return false }
  var index = 0
  while index < expected.rows.len() {
    if expected.rows[index] != actual.rows[index] { return false }
    index += 1
  }
  true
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

proc scenario_auto_vacuum(stats_in: Stats) -> Result[Stats] {
  var stats = stats_in
  let odb = sqlite.memory()?
  let state = fresh_state()?
  let sqls = [
    "PRAGMA busy_timeout = 0",
    "PRAGMA auto_vacuum",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA auto_vacuum",
    "PRAGMA page_count",
    "PRAGMA auto_vacuum = FULL",
    "PRAGMA auto_vacuum",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA auto_vacuum",
    "PRAGMA auto_vacuum = NONE",
    "PRAGMA auto_vacuum",
    "PRAGMA auto_vacuum = XYZ",
    "PRAGMA auto_vacuum",
    "PRAGMA incremental_vacuum",
    "PRAGMA page_count",
  ]
  let result = run_sqls(stats, state, odb, "auto_vacuum", sqls)?
  stats = result.stats
  let _ = odb.close()?

  let odb_locked = sqlite.memory()?
  let state_locked = fresh_state()?
  let locked_sqls = [
    "PRAGMA busy_timeout = 0",
    "CREATE TABLE t(a)",
    "PRAGMA auto_vacuum",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA auto_vacuum",
    "PRAGMA page_count",
    "PRAGMA incremental_vacuum",
    "PRAGMA page_count",
    "PRAGMA auto_vacuum = FULL",
    "PRAGMA auto_vacuum",
  ]
  let locked_result = run_sqls(stats, state_locked, odb_locked, "auto_vacuum_locked", locked_sqls)?
  stats = locked_result.stats
  let _ = odb_locked.close()?

  let odb_header = sqlite.memory()?
  let state_header = fresh_state()?
  let header_sqls = [
    "PRAGMA busy_timeout = 0",
    "PRAGMA user_version = 1",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA auto_vacuum",
    "PRAGMA page_count",
    "PRAGMA auto_vacuum = NONE",
    "PRAGMA auto_vacuum",
  ]
  let header_result = run_sqls(stats, state_header, odb_header, "auto_vacuum_header", header_sqls)?
  stats = header_result.stats
  let _ = odb_header.close()?

  let odb_qonly = sqlite.memory()?
  let state_qonly = fresh_state()?
  let qonly_sqls = [
    "PRAGMA busy_timeout = 0",
    "PRAGMA query_only = ON",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA query_only = OFF",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA auto_vacuum",
    "PRAGMA page_count",
  ]
  let qonly_result = run_sqls(stats, state_qonly, odb_qonly, "auto_vacuum_query_only", qonly_sqls)?
  stats = qonly_result.stats
  let _ = odb_qonly.close()?

  let odb_rollback = sqlite.memory()?
  let state_rollback = fresh_state()?
  let rollback_sqls = [
    "PRAGMA busy_timeout = 0",
    "BEGIN",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA auto_vacuum",
    "PRAGMA page_count",
    "ROLLBACK",
    "PRAGMA auto_vacuum",
    "PRAGMA page_count",
    "PRAGMA auto_vacuum = FULL",
    "PRAGMA auto_vacuum",
    "PRAGMA page_count",
  ]
  let rollback_result = run_sqls(stats, state_rollback, odb_rollback, "auto_vacuum_rollback", rollback_sqls)?
  stats = rollback_result.stats
  let _ = odb_rollback.close()?

  let odb_inc_rollback = sqlite.memory()?
  let state_inc_rollback = fresh_state()?
  let inc_rollback_sqls = [
    "PRAGMA busy_timeout = 0",
    "BEGIN",
    "PRAGMA incremental_vacuum",
    "PRAGMA page_count",
    "ROLLBACK",
    "PRAGMA page_count",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA auto_vacuum",
  ]
  let inc_rollback_result = run_sqls(stats, state_inc_rollback, odb_inc_rollback, "incremental_rollback", inc_rollback_sqls)?
  stats = inc_rollback_result.stats
  let _ = odb_inc_rollback.close()?

  let odb_header_rollback = sqlite.memory()?
  let state_header_rollback = fresh_state()?
  let header_rollback_sqls = [
    "PRAGMA busy_timeout = 0",
    "BEGIN",
    "PRAGMA user_version = 5",
    "PRAGMA user_version",
    "PRAGMA page_count",
    "ROLLBACK",
    "PRAGMA user_version",
    "PRAGMA page_count",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "PRAGMA auto_vacuum",
  ]
  let header_rollback_result = run_sqls(stats, state_header_rollback, odb_header_rollback, "header_rollback", header_rollback_sqls)?
  stats = header_rollback_result.stats
  let _ = odb_header_rollback.close()?

  let odb_writes = sqlite.memory()?
  let state_writes = fresh_state()?
  let writes_sqls = [
    "PRAGMA busy_timeout = 0",
    "PRAGMA auto_vacuum = INCREMENTAL",
    "CREATE TABLE t(a INTEGER PRIMARY KEY, v TEXT)",
    "INSERT INTO t VALUES(1, 'x')",
    "SELECT a, v FROM t",
    "PRAGMA integrity_check",
    "PRAGMA table_info(t)",
    "PRAGMA auto_vacuum",
    "PRAGMA application_id = 7",
    "PRAGMA application_id",
  ]
  let writes_result = run_sqls(stats, state_writes, odb_writes, "auto_vacuum_writes", writes_sqls)?
  stats = writes_result.stats
  let _ = odb_writes.close()?
  Ok(stats)
}

proc run_tvf(stats_in: Stats, state: pragma.State, odb, label: Str, name: Str, args: List[value.Value], oracle_sql: Str) -> Result[PairResult] {
  let expected = oracle_run(odb, oracle_sql)?
  var actual = Outcome(ok: false, code: 0, message: "", columns: [], rows: [])
  match pragma.table_function(state.connection.snapshot, state.connection.limits, name, args) {
    Err(error) => { actual = native_error_outcome(error) },
    Ok(outcome) => {
      match outcome {
        pragma.PragmaTable(data) => {
          var rows: List[List[Str]] = []
          for row in data.rows {
            rows += [row_keys(row)]
          }
          actual = Outcome(ok: true, code: 0, message: "", columns: data.columns, rows: rows)
        },
        pragma.UnknownFunction => {
          actual = Outcome(ok: true, code: 0, message: "", columns: [], rows: [])
        },
      }
    },
  }
  let stats = compare_outcomes(stats_in, label, expected, actual)
  Ok(PairResult(stats: stats, state: state))
}

proc scenario_tables(stats_in: Stats) -> Result[Stats] {
  var stats = stats_in
  let odb = sqlite.memory()?
  var state = fresh_state()?
  let sqls = [
    "PRAGMA busy_timeout = 0",
    "CREATE TABLE pa_vac(id INTEGER PRIMARY KEY, v TEXT)",
    "INSERT INTO pa_vac VALUES(1, 'a'), (2, 'b'), (3, 'c')",
    "DELETE FROM pa_vac WHERE id <> 2",
    "SELECT id, v FROM pa_vac",
    "PRAGMA page_count",
    "CREATE TABLE pa_tba(id INTEGER PRIMARY KEY, name TEXT NOT NULL DEFAULT 'x', score REAL)",
    "PRAGMA page_count",
    "CREATE TABLE t1(x varchar(10), y, z INTEGER NOT NULL DEFAULT (1+2), w TEXT DEFAULT 5)",
    "CREATE TABLE t2(a, b, PRIMARY KEY(b, a))",
    "CREATE TABLE t4(a, b, c, PRIMARY KEY(c, a)) WITHOUT ROWID",
    "CREATE TABLE t5(a INTEGER, b INTEGER, PRIMARY KEY(a, b))",
    "CREATE TABLE t7(a TEXT UNIQUE, b BLOB DEFAULT x'ff')",
    "CREATE TABLE \"a b\"(x)",
    "CREATE TABLE \"123\"(a)",
    "CREATE TABLE st(a INTEGER, b TEXT) STRICT",
    "CREATE INDEX t1_x ON t1(x)",
    "CREATE VIEW v1 AS SELECT x, y FROM t1",
    "CREATE VIEW v2(p, q) AS SELECT a, b FROM t2",
    "CREATE VIEW bad AS SELECT missing FROM t1",
    "PRAGMA page_count",
    "PRAGMA database_list",
    "PRAGMA table_info(pa_tba)",
    "PRAGMA table_info('pa_tba')",
    "PRAGMA table_info(PA_TBA)",
    "PRAGMA main.table_info(pa_tba)",
    "PRAGMA table_info(pa_absent)",
    "PRAGMA table_info(t1)",
    "PRAGMA table_info(t2)",
    "PRAGMA table_info(t4)",
    "PRAGMA table_info(t5)",
    "PRAGMA table_info(t7)",
    "PRAGMA table_info('a b')",
    "PRAGMA table_info(\"a b\")",
    "PRAGMA table_info(123)",
    "PRAGMA table_info(st)",
    "PRAGMA table_info(v1)",
    "PRAGMA table_info(v2)",
    "PRAGMA table_info(bad)",
    "PRAGMA table_info(sqlite_schema)",
    "PRAGMA table_xinfo(pa_tba)",
    "PRAGMA table_xinfo(t1)",
    "PRAGMA table_xinfo(t4)",
    "PRAGMA table_xinfo(v1)",
    "PRAGMA table_xinfo(pa_absent)",
    "PRAGMA integrity_check",
    "PRAGMA quick_check",
    "PRAGMA integrity_check(pa_tba)",
    "PRAGMA quick_check(pa_tba)",
    "PRAGMA integrity_check('pa_tba')",
    "PRAGMA integrity_check(\"pa_tba\")",
    "PRAGMA integrity_check(5)",
    "PRAGMA quick_check(5)",
    "PRAGMA integrity_check(1)",
    "PRAGMA quick_check(1)",
    "PRAGMA integrity_check(0)",
    "PRAGMA quick_check(0)",
    "PRAGMA integrity_check(-2)",
    "PRAGMA quick_check(-2)",
    "PRAGMA integrity_check('5')",
    "PRAGMA integrity_check(\"5\")",
    "PRAGMA integrity_check(t1)",
    "PRAGMA quick_check(t1)",
    "PRAGMA integrity_check(t4)",
    "PRAGMA quick_check(t4)",
    "PRAGMA integrity_check(v1)",
    "PRAGMA quick_check(v1)",
    "PRAGMA integrity_check(v2)",
    "PRAGMA quick_check(v2)",
    "PRAGMA integrity_check(bad)",
    "PRAGMA quick_check(bad)",
    "PRAGMA integrity_check(sqlite_schema)",
    "PRAGMA quick_check(sqlite_schema)",
    "PRAGMA integrity_check(nope)",
    "PRAGMA quick_check(nope)",
    "PRAGMA foreign_key_check",
  ]
  let result = run_sqls(stats, state, odb, "tables", sqls)?
  stats = result.stats
  state = result.state
  let tvf_cases = [
    PragmaCase(label: "info_pa", sql: "SELECT * FROM pragma_table_info('pa_tba')"),
    PragmaCase(label: "info_schema", sql: "SELECT * FROM pragma_table_info('pa_tba', 'main')"),
    PragmaCase(label: "info_missing", sql: "SELECT * FROM pragma_table_info('missing')"),
    PragmaCase(label: "info_empty", sql: "SELECT * FROM pragma_table_info()"),
    PragmaCase(label: "xinfo_t1", sql: "SELECT * FROM pragma_table_xinfo('t1')"),
    PragmaCase(label: "info_space", sql: "SELECT * FROM pragma_table_info('a b')"),
    PragmaCase(label: "info_view", sql: "SELECT * FROM pragma_table_info('v1')"),
  ]
  for item in tvf_cases {
    if item.label == "info_pa" {
      let r = run_tvf(stats, state, odb, "tvf.info_pa", "pragma_table_info", [value.SqlText(bytes.from_text("pa_tba"))], item.sql)?
      stats = r.stats
    } else if item.label == "info_schema" {
      let r = run_tvf(stats, state, odb, "tvf.info_schema", "pragma_table_info", [value.SqlText(bytes.from_text("pa_tba")), value.SqlText(bytes.from_text("main"))], item.sql)?
      stats = r.stats
    } else if item.label == "info_missing" {
      let r = run_tvf(stats, state, odb, "tvf.info_missing", "pragma_table_info", [value.SqlText(bytes.from_text("missing"))], item.sql)?
      stats = r.stats
    } else if item.label == "info_empty" {
      let r = run_tvf(stats, state, odb, "tvf.info_empty", "pragma_table_info", [], item.sql)?
      stats = r.stats
    } else if item.label == "xinfo_t1" {
      let r = run_tvf(stats, state, odb, "tvf.xinfo_t1", "pragma_table_xinfo", [value.SqlText(bytes.from_text("t1"))], item.sql)?
      stats = r.stats
    } else if item.label == "info_space" {
      let r = run_tvf(stats, state, odb, "tvf.info_space", "pragma_table_info", [value.SqlText(bytes.from_text("a b"))], item.sql)?
      stats = r.stats
    } else {
      let r = run_tvf(stats, state, odb, "tvf.info_view", "pragma_table_info", [value.SqlText(bytes.from_text("v1"))], item.sql)?
      stats = r.stats
    }
  }
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_foreign_keys(stats_in: Stats) -> Result[Stats] {
  var stats = stats_in
  let odb = sqlite.memory()?
  let state = fresh_state()?
  let sqls = [
    "PRAGMA busy_timeout = 0",
    "CREATE TABLE parent(id INTEGER PRIMARY KEY)",
    "CREATE TABLE child(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES parent(id))",
    "CREATE TABLE child_wr(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES parent(id)) WITHOUT ROWID",
    "PRAGMA foreign_keys = OFF",
    "PRAGMA foreign_keys",
    "INSERT INTO parent VALUES(1)",
    "INSERT INTO child VALUES(1, 1), (2, 99), (3, 98)",
    "INSERT INTO child_wr VALUES(9, 77)",
    "PRAGMA foreign_key_check",
    "PRAGMA foreign_key_check(child)",
    "PRAGMA foreign_key_check(child_wr)",
    "PRAGMA foreign_key_check(parent)",
    "PRAGMA foreign_key_check(nope)",
    "PRAGMA table_info(child)",
    "DELETE FROM child WHERE id = 1",
    "PRAGMA foreign_key_check",
    "PRAGMA foreign_keys = ON",
    "PRAGMA foreign_keys",
    "PRAGMA foreign_key_check",
    "PRAGMA foreign_key_check(child)",
    "PRAGMA foreign_keys = OFF",
    "DELETE FROM child WHERE id IN (2, 3)",
    "PRAGMA foreign_key_check",
    "PRAGMA foreign_keys = ON",
    "PRAGMA foreign_keys = OFF",
    "CREATE TABLE \"p\"(id INTEGER PRIMARY KEY)",
    "CREATE TABLE \"q p\"(id INTEGER PRIMARY KEY)",
    "CREATE TABLE \"child multi\"(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES \"q p\"(id))",
    "CREATE TABLE \"weird \"(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id))",
    "CREATE TABLE \"child wr\"(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES \"q p\"(id)) WITHOUT ROWID",
    "INSERT INTO \"child multi\" VALUES(1, 99)",
    "INSERT INTO \"weird \" VALUES(2, 98)",
    "INSERT INTO \"child wr\" VALUES(3, 97)",
    "PRAGMA foreign_key_check",
    "PRAGMA foreign_key_check(\"q p\")",
    "PRAGMA foreign_key_check(\"child multi\")",
    "PRAGMA foreign_key_check(\"weird \")",
    "PRAGMA foreign_key_check(\"child wr\")",
    "PRAGMA foreign_keys = ON",
  ]
  let result = run_sqls(stats, state, odb, "foreign_keys", sqls)?
  stats = result.stats
  let _ = odb.close()?
  Ok(stats)
}

proc expect_unsupported(stats_in: Stats, state: pragma.State, label: Str, sql: Str, expected_feature: Str) -> Result[Stats] {
  var stats = note_case(stats_in)
  let before = snapshot_pages(state.connection.snapshot)?
  let maybe = parser.parse_next(sql, limits())?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "empty refusal statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  var feature_seen = ""
  var unsupported = false
  match parsed.statement {
    ast.RunPragma(item) => {
      match pragma.execute(state, item) {
        Err(error) => {
          match error {
            failure.DbError.Unsupported {feature, ..} => {
              unsupported = true
              feature_seen = feature
            },
            else => {},
          }
        },
        Ok(_) => {},
      }
    },
    else => {},
  }
  stats = note_bool(stats, label + " unsupported", unsupported, "unsupported", feature_seen)
  stats = check_text(stats, label + " feature", expected_feature, feature_seen)
  let after = snapshot_pages(state.connection.snapshot)?
  stats = note_bool(stats, label + " immutable", before == after, "same", "changed")
  stats.refusals += 1
  Ok(stats)
}

proc expect_readonly(stats_in: Stats, state: pragma.State, label: Str, sql: Str) -> Result[Stats] {
  var stats = note_case(stats_in)
  let before = snapshot_pages(state.connection.snapshot)?
  let maybe = parser.parse_next(sql, limits())?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "empty readonly statement"))
  }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  var code = 0
  var message = ""
  var ok = true
  match parsed.statement {
    ast.RunPragma(item) => {
      match pragma.execute(state, item) {
        Err(error) => {
          ok = false
          code = failure.result_code(error).primary
          message = native_message(error)
        },
        Ok(_) => {},
      }
    },
    else => {},
  }
  stats = note_bool(stats, label + " refused", !ok, "error", "ok")
  stats = check_int(stats, label + " code", 8, code)
  stats = check_text(stats, label + " message", "attempt to write a readonly database", message)
  let after = snapshot_pages(state.connection.snapshot)?
  stats = note_bool(stats, label + " immutable", before == after, "same", "changed")
  stats.refusals += 1
  Ok(stats)
}

proc scenario_refusals(stats_in: Stats) -> Result[Stats] {
  var stats = stats_in
  let state = fresh_state()?
  let names = [
    "analysis_limit", "automatic_index", "cache_spill", "case_sensitive_like", "cell_size_check",
    "checkpoint_fullfsync", "collation_list", "compile_options", "count_changes", "data_version",
    "default_cache_size", "empty_result_callbacks",
    "foreign_key_list", "freelist_count", "full_column_names", "fullfsync", "function_list",
    "hard_heap_limit", "index_info", "index_list", "index_xinfo", "lock_proxy_file", "module_list",
    "pragma_list", "read_uncommitted", "reverse_unordered_selects",
    "schema_version", "secure_delete", "short_column_names", "shrink_memory", "soft_heap_limit",
    "table_list", "temp_store_directory", "threads", "writable_schema",
  ]
  for name in names {
    let sql = f"PRAGMA {name}(x)"
    stats = expect_unsupported(stats, state, "refuse." + name, sql, "PRAGMA " + name)?
  }
  stats = expect_unsupported(stats, state, "refuse.page_size", "PRAGMA page_size = 8192", "PRAGMA page_size")?
  stats = expect_unsupported(stats, state, "refuse.encoding", "PRAGMA encoding = 'UTF-16'", "PRAGMA encoding")?
  stats = expect_unsupported(stats, state, "refuse.wal_full", "PRAGMA wal_checkpoint(FULL)", "PRAGMA wal_checkpoint")?
  stats = expect_unsupported(stats, state, "refuse.wal_restart", "PRAGMA wal_checkpoint(RESTART)", "PRAGMA wal_checkpoint")?
  stats = expect_unsupported(stats, state, "refuse.temp_schema", "PRAGMA temp.page_count", "temp pragma schema")?

  var ro_connection = state.connection
  ro_connection.mode = conn.OpenReadOnly
  let ro_state = pragma.State(connection: ro_connection, settings: state.settings)
  let read = pragma.execute(ro_state, ast.Pragma(schema: null, name: "user_version", argument: null))?
  var read_rows: List[List[Str]] = []
  for row in read.cursor.rows {
    read_rows += [row_keys(row)]
  }
  let read_columns = read.cursor.columns
  let read_ok = read_columns.len() == 1 and read_columns[0] == "user_version" and read_rows.len() == 1 and read_rows[0].len() == 1 and read_rows[0][0] == "i0"
  var ro_stats = note_bool(stats, "readonly read allowed", read_ok, "user_version 0", "other")
  stats = ro_stats
  stats = expect_readonly(stats, ro_state, "readonly.user_version", "PRAGMA user_version = 5")?
  stats = expect_readonly(stats, ro_state, "readonly.application_id", "PRAGMA application_id = 5")?
  stats = expect_readonly(stats, ro_state, "readonly.incremental_vacuum", "PRAGMA incremental_vacuum")?
  Ok(stats)
}

pure next_random(state_in: Int) -> Int {
  (state_in * 1103515245 + 12345).word_and(2147483647)
}

proc scenario_pragma_settings(stats_in: Stats) -> Result[Stats] {
  var stats = stats_in
  let odb = sqlite.memory()?
  let state = fresh_state()?
  let sqls = [
    "PRAGMA defer_foreign_keys",
    "PRAGMA recursive_triggers",
    "PRAGMA defer_foreign_keys = 1",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 0",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = ON",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = OFF",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 2",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = -1",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = abc",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 'TRUE'",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = yes",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys = 1",
    "PRAGMA defer_foreign_keys(x)",
    "PRAGMA defer_foreign_keys",
    "PRAGMA defer_foreign_keys(1)",
    "PRAGMA defer_foreign_keys",
    "PRAGMA recursive_triggers = 1",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = 0",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = ON",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = OFF",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = 2",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = -1",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = abc",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = 'TRUE'",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = yes",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers = 1",
    "PRAGMA recursive_triggers(x)",
    "PRAGMA recursive_triggers",
    "PRAGMA recursive_triggers(1)",
    "PRAGMA recursive_triggers",
    "PRAGMA defer_foreign_keys",
  ]
  let result = run_sqls(stats, state, odb, "settings", sqls)?
  stats = result.stats
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_random(stats_in: Stats) -> Result[Stats] {
  var stats = stats_in
  let odb = sqlite.memory()?
  var state = fresh_state()?
  let prime = run_pair(stats, state, odb, "random.prime", "PRAGMA busy_timeout = 0")?
  stats = prime.stats
  state = prime.state
  let kinds = [
    RandomKind(name: "busy_timeout", values: ["-5", "0", "1", "100", "1000", "5000", "9999999999", "abc", "4294967296"]),
    RandomKind(name: "cache_size", values: ["-65536", "-2000", "0", "1", "2000", "4294967296", "-5", "abc"]),
    RandomKind(name: "max_page_count", values: ["-5", "0", "1", "10", "1000", "4294967294", "4294967295", "abc"]),
    RandomKind(name: "wal_autocheckpoint", values: ["-1", "0", "1", "1000", "2147483647", "4294967296", "abc"]),
    RandomKind(name: "journal_size_limit", values: ["-5", "-1", "0", "100", "1000", "2147483648", "abc"]),
    RandomKind(name: "temp_store", values: ["MEMORY", "FILE", "DEFAULT", "0", "1", "2", "3", "xyz"]),
    RandomKind(name: "foreign_keys", values: ["ON", "OFF", "1", "0", "2", "ABC", "TRUE", "FALSE"]),
    RandomKind(name: "ignore_check_constraints", values: ["ON", "OFF", "1", "0", "2", "ABC", "TRUE", "FALSE"]),
    RandomKind(name: "legacy_alter_table", values: ["ON", "OFF", "1", "0", "2", "ABC", "TRUE", "FALSE"]),
    RandomKind(name: "trusted_schema", values: ["ON", "OFF", "1", "0", "2", "ABC", "TRUE", "FALSE"]),
    RandomKind(name: "query_only", values: ["ON", "OFF", "1", "0", "2", "ABC"]),
    RandomKind(name: "synchronous", values: ["OFF", "NORMAL", "FULL", "EXTRA", "0", "1", "2", "3", "4", "7", "-1", "ABC"]),
  ]
  var seed = 20261225
  var step = 0
  while step < 300 {
    seed = next_random(seed)
    let kind_index = seed % kinds.len()
    let choice_seed = next_random(seed)
    let values = kinds[kind_index].values
    let pragma_name = kinds[kind_index].name
    let chosen = values[choice_seed % values.len()]
    let set_sql = f"PRAGMA {pragma_name} = {chosen}"
    let query_sql = f"PRAGMA {pragma_name}"
    let set_result = run_pair(stats, state, odb, f"random.{step}.set", set_sql)?
    stats = set_result.stats
    state = set_result.state
    let query_result = run_pair(stats, state, odb, f"random.{step}.get", query_sql)?
    stats = query_result.stats
    state = query_result.state
    seed = next_random(seed)
    step += 1
  }
  let _ = odb.close()?
  Ok(stats)
}

proc check_settings_codec(stats_in: Stats) -> Result[Stats] {
  var stats = note_case(stats_in)
  let base = pragma.defaults()
  var changed = base
  changed.auto_vacuum = 2
  changed.locked = true
  changed.busy_timeout = 5000
  changed.cache_size = -65536
  changed.ignore_check_constraints = true
  changed.legacy_alter_table = true
  changed.locking_mode = true
  changed.defer_foreign_keys = true
  changed.recursive_triggers = true
  changed.max_page_count = 1234
  changed.trusted_schema = false
  changed.query_only = true
  changed.wal_autocheckpoint = 0
  changed.journal_size_limit = 100
  changed.mmap_size = 999
  changed.temp_store = 2
  changed.sync_level = 5
  let text = pragma.encode(changed)
  let decoded = pragma.decode(text)
  stats = check_text(stats, "codec full round trip", text, pragma.encode(decoded))
  let empty = pragma.decode("")
  stats = check_text(stats, "codec empty is defaults", pragma.encode(base), pragma.encode(empty))
  let unknown = pragma.decode("v1;unexpected=9")
  stats = check_text(stats, "codec ignores unknown keys", pragma.encode(base), pragma.encode(unknown))
  let nulled = pragma.decode("v1;av=x;sy=x")
  stats = check_text(stats, "codec null optionals", pragma.encode(base), pragma.encode(nulled))
  Ok(stats)
}

proc patched_byte(raw: Bytes, offset: Int, replacement: Int) -> Result[Bytes] {
  var octets: List[Int] = []
  for i in range(raw.len()) {
    if i == offset { octets += [replacement] } else { octets += [raw.byte_at(i) ?? 0] }
  }
  match bytes.from_ints(octets) {
    Ok(out) => Ok(out),
    Err(error) => Err(failure.DbError.Misuse(message: error.message)),
  }
}

pure raw_u32(data: Bytes, at: Int) -> Int {
  ((data.byte_at(at) ?? 0) * 16777216) + ((data.byte_at(at + 1) ?? 0) * 65536) + ((data.byte_at(at + 2) ?? 0) * 256) + (data.byte_at(at + 3) ?? 0)
}

proc build_scope_corrupt(clean: Path, corrupt: Path) -> Result[Unit] {
  let _ = clean.remove()
  let _ = corrupt.remove()
  let db = sqlite.open(clean)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute("CREATE TABLE a(id INTEGER PRIMARY KEY, x TEXT NOT NULL, u TEXT UNIQUE)")?
  let _ = db.execute("CREATE INDEX a_x ON a(x)")?
  let _ = db.execute("CREATE TABLE b(id INTEGER PRIMARY KEY, y TEXT NOT NULL, z INT CHECK(z >= 0))")?
  let _ = db.execute("CREATE INDEX b_y ON b(y)")?
  let _ = db.execute("CREATE VIEW va AS SELECT id, x FROM a")?
  let _ = db.execute("CREATE VIEW vb AS SELECT id, y FROM b")?
  for i in range(1, 16) {
    let _ = db.execute(f"INSERT INTO a VALUES ({i}, 'ax{i}', 'u{i}')")?
  }
  for i in range(1, 81) {
    let _ = db.execute(f"INSERT INTO b VALUES ({i}, 'by{i}zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz', {i})")?
  }
  let answer = db.query("SELECT rootpage FROM sqlite_schema WHERE type = 'table' AND name = 'b'")?
  let _ = db.close()
  var root = 0
  if answer.rows.len() > 0 {
    let dynamic: Any = answer.rows[0][0]
    if dynamic is Int { root = dynamic }
  }
  assert root > 1, "b has a root page"
  let raw = clean.read_bytes()?
  let root_start = (root - 1) * 512
  assert (raw.byte_at(root_start) ?? 0) == 5, "b root is an interior table page"
  let child = raw_u32(raw, root_start + 8)
  assert child > root, "b interior page has a child leaf"
  let child_start = (child - 1) * 512
  let once = patched_byte(raw, child_start + 8, 255)?
  let mutated = patched_byte(once, child_start + 9, 255)?
  let _ = corrupt.write(mutated)?
  Ok(())
}

proc state_from_corrupt(path: Path) -> Result[pragma.State] {
  let snapshot = integrity.open_database(path)?
  let loaded = catalog.load(snapshot, limits())?
  let connection = conn.Connection(mode: conn.OpenReadOnly, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: limits(), foreign_keys: true, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: "", attached: [])
  Ok(pragma.State(connection: connection, settings: pragma.defaults()))
}

proc state_with_corrupt_root(clean: Path, out: Path) -> Result[pragma.State] {
  let _ = out.remove()
  let db = sqlite.open(clean)?
  let answer = db.query("SELECT rootpage FROM sqlite_schema WHERE type = 'table' AND name = 'b'")?
  let _ = db.close()?
  var root = 0
  if answer.rows.len() > 0 {
    let dynamic: Any = answer.rows[0][0]
    if dynamic is Int { root = dynamic }
  }
  assert root > 1, "b has a root page"
  let raw = clean.read_bytes()?
  let start = (root - 1) * 512
  let once = patched_byte(raw, start + 8, 255)?
  let mutated = patched_byte(once, start + 9, 255)?
  let _ = out.write(mutated)?
  let clean_snapshot = integrity.open_database(clean)?
  let loaded = catalog.load(clean_snapshot, limits())?
  let corrupt_snapshot = integrity.open_database(out)?
  let connection = conn.Connection(mode: conn.OpenReadOnly, snapshot: corrupt_snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: limits(), foreign_keys: true, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: "", attached: [])
  Ok(pragma.State(connection: connection, settings: pragma.defaults()))
}

pure reports_ok(outcome: Outcome) -> Bool {
  outcome.ok and outcome.rows.len() == 1 and outcome.rows[0].len() == 1 and outcome.rows[0][0] == value_key(value.SqlText(bytes.from_text("ok")))
}

proc build_notnull_fixture(path: Path) -> Result[Unit] {
  let _ = path.remove()
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute("CREATE TABLE t1(a TEXT NOT NULL)")?
  let _ = db.execute("CREATE TABLE t2(b TEXT NOT NULL)")?
  let _ = db.execute("INSERT INTO t1 VALUES('')")?
  let _ = db.execute("INSERT INTO t2 VALUES('')")?
  let answer = db.query("SELECT rootpage FROM sqlite_schema WHERE type = 'table' AND name IN ('t1', 't2') ORDER BY rootpage")?
  let _ = db.close()?
  var roots: List[Int] = []
  for row in answer.rows {
    let dynamic: Any = row[0]
    if dynamic is Int { roots += [dynamic] }
  }
  assert roots.len() == 2, "notnull fixture has two tables"
  var mutated = path.read_bytes()?
  for root in roots {
    let page_start = (root - 1) * 512
    let cell = ((mutated.byte_at(page_start + 8) ?? 0) * 256) + (mutated.byte_at(page_start + 9) ?? 0)
    mutated = patched_byte(mutated, page_start + cell + 3, 0)?
  }
  let _ = path.write(mutated)?
  Ok(())
}

proc scenario_integrity_scope(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let clean = dir / "scope_clean.db"
  let corrupt = dir / "scope_corrupt.db"
  build_scope_corrupt(clean, corrupt)?
  let state = state_from_corrupt(corrupt)?
  let odb = sqlite.open(corrupt)?
  let ok_sqls = [
    "PRAGMA integrity_check(a)",
    "PRAGMA quick_check(a)",
    "PRAGMA integrity_check(A)",
    "PRAGMA quick_check(A)",
    "PRAGMA integrity_check(va)",
    "PRAGMA quick_check(va)",
    "PRAGMA integrity_check(vb)",
    "PRAGMA quick_check(vb)",
    "PRAGMA integrity_check(sqlite_schema)",
    "PRAGMA quick_check(sqlite_schema)",
  ]
  for sql in ok_sqls {
    let label = "scope.ok." + sql
    let expected = oracle_run(odb, sql)?
    let native = native_sql(state, sql)?
    stats = note_bool(stats, label + " oracle ok", reports_ok(expected), "ok", "not ok")
    stats = note_bool(stats, label + " native ok", reports_ok(native.outcome), "ok", "not ok")
    stats = compare_outcomes(stats, label, expected, native.outcome)
  }
  for sql in ["PRAGMA integrity_check(nope)", "PRAGMA quick_check(nope)"] {
    let label = "scope.unknown." + sql
    let expected = oracle_run(odb, sql)?
    let native = native_sql(state, sql)?
    stats = compare_outcomes(stats, label, expected, native.outcome)
  }
  let corrupt_cases = [
    ScopeCase(sql: "PRAGMA integrity_check", limit: 0),
    ScopeCase(sql: "PRAGMA quick_check", limit: 0),
    ScopeCase(sql: "PRAGMA integrity_check(b)", limit: 0),
    ScopeCase(sql: "PRAGMA quick_check(b)", limit: 0),
    ScopeCase(sql: "PRAGMA integrity_check(B)", limit: 0),
    ScopeCase(sql: "PRAGMA integrity_check(1)", limit: 1),
    ScopeCase(sql: "PRAGMA quick_check(1)", limit: 1),
    ScopeCase(sql: "PRAGMA integrity_check(2)", limit: 2),
    ScopeCase(sql: "PRAGMA integrity_check(0)", limit: 0),
    ScopeCase(sql: "PRAGMA integrity_check(-2)", limit: 2),
    ScopeCase(sql: "PRAGMA quick_check(0)", limit: 0),
  ]
  for item in corrupt_cases {
    let label = "scope.corrupt." + item.sql
    let expected = oracle_run(odb, item.sql)?
    let native = native_sql(state, item.sql)?
    stats = note_case(stats)
    stats = note_bool(stats, label + " agrees not ok", reports_ok(expected) == reports_ok(native.outcome), f"ok={reports_ok(expected)}", f"ok={reports_ok(native.outcome)}")
    stats = note_bool(stats, label + " oracle not ok", !reports_ok(expected), "not ok", "ok")
    stats = note_bool(stats, label + " native not ok", !reports_ok(native.outcome), "not ok", "ok")
    if item.limit > 0 {
      if expected.ok {
        stats = note_bool(stats, label + " oracle row cap", expected.rows.len() <= item.limit, f"<= {item.limit}", f"{expected.rows.len()}")
      }
      if native.outcome.ok {
        stats = note_bool(stats, label + " native row cap", native.outcome.rows.len() <= item.limit, f"<= {item.limit}", f"{native.outcome.rows.len()}")
      }
    }
  }
  let _ = odb.close()?
  let root_corrupt = dir / "scope_root_corrupt.db"
  let root_state = state_with_corrupt_root(clean, root_corrupt)?
  let odb_root = sqlite.open(root_corrupt)?
  let root_ok_sqls = [
    "PRAGMA integrity_check(a)",
    "PRAGMA quick_check(a)",
    "PRAGMA integrity_check(A)",
    "PRAGMA integrity_check(va)",
    "PRAGMA quick_check(vb)",
    "PRAGMA integrity_check(sqlite_schema)",
    "PRAGMA quick_check(sqlite_schema)",
  ]
  for sql in root_ok_sqls {
    let label = "scope.root_ok." + sql
    let expected = oracle_run(odb_root, sql)?
    let native = native_sql(root_state, sql)?
    stats = note_bool(stats, label + " oracle ok", reports_ok(expected), "ok", "not ok")
    stats = note_bool(stats, label + " native ok", reports_ok(native.outcome), "ok", "not ok")
    stats = compare_outcomes(stats, label, expected, native.outcome)
  }
  for sql in ["PRAGMA integrity_check(b)", "PRAGMA quick_check(b)"] {
    let label = "scope.root_bad." + sql
    let expected = oracle_run(odb_root, sql)?
    let native = native_sql(root_state, sql)?
    stats = note_case(stats)
    stats = note_bool(stats, label + " agrees not ok", reports_ok(expected) == reports_ok(native.outcome), f"ok={reports_ok(expected)}", f"ok={reports_ok(native.outcome)}")
    stats = note_bool(stats, label + " oracle not ok", !reports_ok(expected), "not ok", "ok")
    stats = note_bool(stats, label + " native not ok", !reports_ok(native.outcome), "not ok", "ok")
  }
  for sql in ["PRAGMA integrity_check(nope)", "PRAGMA quick_check(nope)"] {
    let label = "scope.root_unknown." + sql
    let expected = oracle_run(odb_root, sql)?
    let native = native_sql(root_state, sql)?
    stats = compare_outcomes(stats, label, expected, native.outcome)
  }
  let _ = odb_root.close()?
  let notnull_path = dir / "notnull.db"
  build_notnull_fixture(notnull_path)?
  let notnull_state = state_from_corrupt(notnull_path)?
  let odb_notnull = sqlite.open(notnull_path)?
  let cap_sqls = [
    "PRAGMA integrity_check",
    "PRAGMA integrity_check(1)",
    "PRAGMA integrity_check(2)",
    "PRAGMA integrity_check(5)",
    "PRAGMA integrity_check(0)",
    "PRAGMA integrity_check(-2)",
    "PRAGMA quick_check",
    "PRAGMA quick_check(1)",
    "PRAGMA quick_check(2)",
  ]
  for sql in cap_sqls {
    let label = "scope.cap." + sql
    let expected = oracle_run(odb_notnull, sql)?
    let native = native_sql(notnull_state, sql)?
    stats = note_bool(stats, label + " success same", expected.ok == native.outcome.ok, f"ok={expected.ok}", f"ok={native.outcome.ok}")
    if expected.ok and native.outcome.ok {
      stats = check_int(stats, label + " row count", expected.rows.len(), native.outcome.rows.len())
      stats = check_int(stats, label + " column count", expected.columns.len(), native.outcome.columns.len())
      if sql == "PRAGMA integrity_check(1)" or sql == "PRAGMA quick_check(1)" {
        let needle = bytes.from_text("NULL value in t").hex()
        let single = native.outcome.rows.len() == 1 and native.outcome.rows[0].len() == 1 and native.outcome.rows[0][0].find(needle) != null
        stats = note_bool(stats, label + " single row is a NULL violation", single, "one NULL row", "other")
      } else {
        stats = check_text(stats, label + " rows", row_signatures(expected.rows).join("\n"), row_signatures(native.outcome.rows).join("\n"))
      }
    }
  }
  for sql in ["PRAGMA integrity_check(t1)", "PRAGMA quick_check(t2)"] {
    let expected = oracle_run(odb_notnull, sql)?
    let native = native_sql(notnull_state, sql)?
    stats = compare_outcomes(stats, "scope.cap." + sql, expected, native.outcome)
  }
  let _ = odb_notnull.close()?
  Ok(stats)
}

proc check_negative_control(stats_in: Stats) -> Stats {
  let expected: List[List[Str]] = [["t61", "i1"], ["t62", "i2"]]
  let same: List[List[Str]] = [["t61", "i1"], ["t62", "i2"]]
  let wrong: List[List[Str]] = [["t61", "i1"], ["t62", "i3"]]
  let short: List[List[Str]] = [["t61", "i1"]]
  let outcome_equal = Outcome(ok: true, code: 0, message: "", columns: ["a", "b"], rows: same)
  let outcome_wrong = Outcome(ok: true, code: 0, message: "", columns: ["a", "b"], rows: wrong)
  let outcome_short = Outcome(ok: true, code: 0, message: "", columns: ["a", "b"], rows: short)
  let caught = outcomes_match(outcome_equal, outcome_equal) and !outcomes_match(outcome_equal, outcome_wrong) and !outcomes_match(outcome_equal, outcome_short)
  assert caught, "a deliberately wrong expectation must be detected"
  var stats = note_bool(stats_in, "negative control", caught, "caught", "missed")
  stats.negative_checks += 1
  stats
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var stats = zero_stats()
  stats = scenario_defaults(stats)?
  stats = scenario_roundtrips(stats)?
  stats = scenario_auto_vacuum(stats)?
  stats = scenario_tables(stats)?
  stats = scenario_foreign_keys(stats)?
  stats = scenario_refusals(stats)?
  stats = scenario_pragma_settings(stats)?
  stats = scenario_random(stats)?
  stats = scenario_integrity_scope(stats, dir)?
  stats = check_settings_codec(stats)?
  stats = check_negative_control(stats)
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.mismatches == 0, f"reference found {stats.mismatches} mismatches"
  print f"reference cases={stats.cases} comparisons={stats.comparisons} refusals={stats.refusals} negative_control={stats.negative_checks} mismatches={stats.mismatches}"
  print "reference ok"
}
