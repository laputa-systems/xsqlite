##! Reference comparison of foreign key enforcement against SQLite 3.54.1: immediate and deferred checks, CASCADE, SET NULL, SET DEFAULT, RESTRICT and NO ACTION, self references, composite keys, parent key affinity and collation, foreign key mismatch and missing parent tables, REPLACE and upsert interactions, pre-existing violations, transaction commit checks, seeded random statements, refusals by name, foreign_key_check rows and a negative control.

use src.api.pragma as pragma
use src.catalog.catalog
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.rel.dml.conflict as dml_conflict
use src.rel.dml.foreign_key as foreign_key
use src.rel.dml.update_delete as dml_update_delete
use src.sql.parser
use src.storage.tree.source
use sqlite

type Bind = Union[Int, Float, Str, Bytes, Bool]?
type Stats = {scenarios: Int, comparisons: Int, disagreements: Int, reported: Int, refusals: Int, negative_checks: Int}
type StepResult = {ok: Bool, code: Int, message: Str, fields: List[Int], columns: List[Str], rows: List[List[Str]]}
type NativeStep = {result: StepResult, connection: conn.Connection}
type PairReturn = {stats: Stats, connection: conn.Connection}
type RefusalCase = {sql: Str, feature: Str, message_part: Str}
type RefusalReturn = {stats: Stats, connection: conn.Connection}
type TableSpec = {name: Str, without_rowid: Bool}
type RandomDraw = {value: Int, state: Int}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 100000, sort_rows: 10000)
}

pure zero_stats() -> Stats {
  Stats(scenarios: 0, comparisons: 0, disagreements: 0, reported: 0, refusals: 0, negative_checks: 0)
}

proc note_bool(stats_in: Stats, label: Str, ok: Bool, expected: Str, actual: Str) -> Stats {
  var stats = Stats(scenarios: stats_in.scenarios, comparisons: stats_in.comparisons + 1, disagreements: stats_in.disagreements, reported: stats_in.reported, refusals: stats_in.refusals, negative_checks: stats_in.negative_checks)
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

proc note_scenario(stats: Stats) -> Stats {
  Stats(scenarios: stats.scenarios + 1, comparisons: stats.comparisons, disagreements: stats.disagreements, reported: stats.reported, refusals: stats.refusals, negative_checks: stats.negative_checks)
}

proc count_refusal(stats: Stats) -> Stats {
  Stats(scenarios: stats.scenarios, comparisons: stats.comparisons, disagreements: stats.disagreements, reported: stats.reported, refusals: stats.refusals + 1, negative_checks: stats.negative_checks)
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
    "t" + dynamic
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
    value.SqlText(data) => "t" + data.decode_lossy(),
    value.SqlBlob(data) => "b" + data.hex(),
  }
}

pure native_message(error: failure.DbError) -> Str {
  match error {
    failure.DbError.Sql {message} => message,
    failure.DbError.Constraint {message, ..} => message,
    failure.DbError.Unsupported {message, ..} => message,
    failure.DbError.Mismatch {message} => message,
    failure.DbError.Full {message} => message,
    failure.DbError.Corrupt {message, ..} => message,
    failure.DbError.Misuse {message} => message,
    failure.DbError.TooBig {message} => message,
    failure.DbError.Range {message} => message,
    failure.DbError.ResourceLimit {message, ..} => message,
    else => "other error",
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

proc oracle_error_message(message_in: Str) -> Str {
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

pure ascii_fold(text: Str) -> Str {
  var codes: List[Int] = []
  let length = text.byte_len()
  var index = 0
  while index < length {
    var byte = text.byte_at(index) ?? 0
    if byte >= 65 and byte <= 90 { byte += 32 }
    codes += [byte]
    index += 1
  }
  let packed = bytes.from_ints(codes) ?? b""
  packed.utf8() ?? text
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

proc materialize(snapshot: cpage.Snapshot, path: Path) -> Result[Unit] {
  let all = snapshot_pages(snapshot)?
  match path.write(all) {
    Ok(_) => Ok(()),
    Err(error) => Err(failure.DbError.Io(operation: "write database", message: error.message)),
  }
}

proc prepare_images(dir: Path, label: Str, setup: List[Str], page_size: Int) -> Result[Unit] {
  let base_path = dir / (label + "_setup.db")
  let oracle_path = dir / (label + "_oracle.db")
  let native_path = dir / (label + "_native.db")
  let _ = base_path.remove()
  let _ = oracle_path.remove()
  let _ = native_path.remove()
  let maker = sqlite.open(base_path)?
  let page_sql = f"PRAGMA page_size = {page_size}"
  let _ = maker.execute(page_sql)?
  let _ = maker.execute("PRAGMA foreign_keys = ON")?
  for sql_text in setup {
    let _ = maker.execute(sql_text)?
  }
  let _ = maker.close()?
  let image = base_path.read_bytes()?
  let _ = oracle_path.write(image)?
  let _ = native_path.write(image)?
  Ok(())
}

proc new_connection(snapshot: cpage.Snapshot, loaded: schema.Schema, foreign_keys: Bool) -> conn.Connection {
  conn.Connection(mode: conn.OpenReadWrite, snapshot: snapshot, schema: loaded, state: transaction.AutoCommit, journal: transaction.DeleteJournal, sync: transaction.SyncFull, limits: limits(), foreign_keys: foreign_keys, savepoints: [], last_rowid: 0, changes: 0, total_changes: 0, pragmas: "", attached: [])
}

stream materialized_rows(rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  for row in rows {
    yield row
  }
}

proc empty_cursor() -> conn.Cursor {
  let rows: List[List[value.Value]] = []
  conn.Cursor(columns: [], rows: materialized_rows(rows))
}

proc ok_execution(connection: conn.Connection) -> conn.Execution {
  conn.Execution(connection: connection, cursor: empty_cursor())
}

proc oracle_fields(odb) -> Result[List[Int]] {
  let answer = odb.query("SELECT changes(), last_insert_rowid(), total_changes()")?
  var out: List[Int] = []
  for cell in answer.rows[0] {
    let dynamic: Any = cell
    if dynamic is Int {
      out += [dynamic]
    } else {
      out += [0]
    }
  }
  Ok(out)
}

proc keys_from_sqlite_rows(rows) -> List[List[Str]] {
  var out: List[List[Str]] = []
  for row in rows {
    var cells: List[Str] = []
    for cell in row {
      cells += [cell_key(cell)]
    }
    out += [cells]
  }
  out
}

proc oracle_step(odb, sql_text: Str, has_returning: Bool) -> Result[StepResult] {
  var ok = true
  var code = 0
  var msg = ""
  var columns: List[Str] = []
  var rows: List[List[Str]] = []
  if has_returning {
    match odb.query(sql_text) {
      Ok(answer) => {
        columns = answer.columns
        rows = keys_from_sqlite_rows(answer.rows)
      },
      Err(error) => {
        ok = false
        code = oracle_error_code(error.message)
        msg = oracle_error_message(error.message)
      },
    }
  } else {
    match odb.execute(sql_text) {
      Ok(_) => {},
      Err(error) => {
        ok = false
        code = oracle_error_code(error.message)
        msg = oracle_error_message(error.message)
      },
    }
  }
  let fields = if ok { oracle_fields(odb)? } else { [] }
  Ok(StepResult(ok: ok, code: code, message: msg, fields: fields, columns: columns, rows: rows))
}

pure parsed_has_returning(parsed: ast.Parsed) -> Bool {
  match parsed.statement {
    ast.InsertRows(insert) => insert.returning.len() > 0,
    ast.UpdateRows(update) => update.returning.len() > 0,
    ast.DeleteRows(deletion) => deletion.returning.len() > 0,
    ast.RunPragma(item) => item.argument == null,
    else => false,
  }
}

proc rows_to_keys(rows: Stream[List[value.Value]]) -> List[List[Str]] {
  var out: List[List[Str]] = []
  for row in rows {
    var cells: List[Str] = []
    for item in row {
      cells += [value_key(item)]
    }
    out += [cells]
  }
  out
}

proc native_step(connection: conn.Connection, parsed: ast.Parsed) -> Result[NativeStep] {
  match parsed.statement {
    ast.InsertRows(insert) => {
      match dml_conflict.run_insert(connection, insert, []) {
        Ok(execution) => {
          let next = execution.connection
          let result = StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: execution.cursor.columns, rows: rows_to_keys(execution.cursor.rows))
          Ok(NativeStep(result: result, connection: next))
        },
        Err(error) => {
          match error {
            dml_conflict.DmlFailure.Failed {connection: next, cause} => {
              let result = StepResult(ok: false, code: failure.result_code(cause).extended, message: native_message(cause), fields: [], columns: [], rows: [])
              Ok(NativeStep(result: result, connection: next))
            },
          }
        },
      }
    },
    ast.UpdateRows(update) => {
      match dml_conflict.run_update(connection, update, []) {
        Ok(execution) => {
          let next = execution.connection
          let result = StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: execution.cursor.columns, rows: rows_to_keys(execution.cursor.rows))
          Ok(NativeStep(result: result, connection: next))
        },
        Err(error) => {
          match error {
            dml_conflict.DmlFailure.Failed {connection: next, cause} => {
              let result = StepResult(ok: false, code: failure.result_code(cause).extended, message: native_message(cause), fields: [], columns: [], rows: [])
              Ok(NativeStep(result: result, connection: next))
            },
          }
        },
      }
    },
    ast.DeleteRows(deletion) => {
      match dml_update_delete.run_delete(connection, deletion, []) {
        Ok(execution) => {
          let next = execution.connection
          let result = StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: execution.cursor.columns, rows: rows_to_keys(execution.cursor.rows))
          Ok(NativeStep(result: result, connection: next))
        },
        Err(error) => {
          match error {
            dml_conflict.DmlFailure.Failed {connection: next, cause} => {
              let result = StepResult(ok: false, code: failure.result_code(cause).extended, message: native_message(cause), fields: [], columns: [], rows: [])
              Ok(NativeStep(result: result, connection: next))
            },
          }
        },
      }
    },
    ast.Begin(_) => {
      if connection.state != transaction.AutoCommit {
        let result = StepResult(ok: false, code: 1, message: "cannot start a transaction within a transaction", fields: [], columns: [], rows: [])
        Ok(NativeStep(result: result, connection: connection))
      } else {
        let frame = conn.SavepointFrame(name: "", base: true, snapshot: connection.snapshot, schema: connection.schema, attached: connection.attached)
        var next = connection
        next.state = transaction.ReadTransaction
        next.savepoints = [frame]
        Ok(NativeStep(result: StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: []), connection: next))
      }
    },
    ast.Commit => {
      if connection.state == transaction.AutoCommit {
        let result = StepResult(ok: false, code: 1, message: "cannot commit - no transaction is active", fields: [], columns: [], rows: [])
        Ok(NativeStep(result: result, connection: connection))
      } else {
        if connection.foreign_keys {
          let cat = catalog.load_catalog(connection.snapshot, limits())?
          let base = if connection.savepoints.len() > 0 { connection.savepoints[0].snapshot } else { connection.snapshot }
          match foreign_key.check_commit(base, connection.snapshot, cat, limits(), pragma.decode(connection.pragmas).defer_foreign_keys) {
            Err(error) => {
              let result = StepResult(ok: false, code: failure.result_code(error).extended, message: native_message(error), fields: [], columns: [], rows: [])
              Ok(NativeStep(result: result, connection: connection))
            },
            Ok(_) => {
              var next = pragma.reset_defer_foreign_keys(connection)
              next.state = transaction.AutoCommit
              next.savepoints = []
              Ok(NativeStep(result: StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: []), connection: next))
            },
          }
        } else {
          var next = pragma.reset_defer_foreign_keys(connection)
          next.state = transaction.AutoCommit
          next.savepoints = []
          Ok(NativeStep(result: StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: []), connection: next))
        }
      }
    },
    ast.RollbackAll => {
      if connection.state == transaction.AutoCommit {
        let result = StepResult(ok: false, code: 1, message: "cannot rollback - no transaction is active", fields: [], columns: [], rows: [])
        Ok(NativeStep(result: result, connection: connection))
      } else {
        let base = connection.savepoints[0]
        var next = pragma.reset_defer_foreign_keys(connection)
        next.snapshot = base.snapshot
        next.schema = base.schema
        next.state = transaction.AutoCommit
        next.savepoints = []
        Ok(NativeStep(result: StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: []), connection: next))
      }
    },
    ast.Savepoint(name) => {
      let frame = conn.SavepointFrame(name: name, base: false, snapshot: connection.snapshot, schema: connection.schema, attached: connection.attached)
      var frames = connection.savepoints
      frames += [frame]
      var next = connection
      next.savepoints = frames
      if next.state == transaction.AutoCommit {
        next.state = transaction.ReadTransaction
      }
      Ok(NativeStep(result: StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: []), connection: next))
    },
    ast.Release(name) => {
      let found = find_savepoint(connection.savepoints, name)
      if found == null {
        let result = StepResult(ok: false, code: 1, message: "no such savepoint: " + name, fields: [], columns: [], rows: [])
        Ok(NativeStep(result: result, connection: connection))
      } else {
        let index = found ?? 0
        let remaining = connection.savepoints[..index]
        if remaining.len() == 0 and connection.foreign_keys {
          let base = connection.savepoints[0]
          let cat = catalog.load_catalog(connection.snapshot, limits())?
          match foreign_key.check_commit(base.snapshot, connection.snapshot, cat, limits(), pragma.decode(connection.pragmas).defer_foreign_keys) {
            Err(error) => {
              let result = StepResult(ok: false, code: failure.result_code(error).extended, message: native_message(error), fields: [], columns: [], rows: [])
              return Ok(NativeStep(result: result, connection: connection))
            },
            Ok(_) => {},
          }
        }
        var next = if remaining.len() == 0 { pragma.reset_defer_foreign_keys(connection) } else { connection }
        next.savepoints = remaining
        if next.savepoints.len() == 0 {
          next.state = transaction.AutoCommit
        }
        Ok(NativeStep(result: StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: []), connection: next))
      }
    },
    ast.RollbackTo(name) => {
      let found = find_savepoint(connection.savepoints, name)
      if found == null {
        let result = StepResult(ok: false, code: 1, message: "no such savepoint: " + name, fields: [], columns: [], rows: [])
        Ok(NativeStep(result: result, connection: connection))
      } else {
        let index = found ?? 0
        let frame = connection.savepoints[index]
        var next = connection
        next.snapshot = frame.snapshot
        next.schema = frame.schema
        next.savepoints = connection.savepoints[..index + 1]
        if next.state == transaction.AutoCommit {
          next.state = transaction.ReadTransaction
        }
        Ok(NativeStep(result: StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: []), connection: next))
      }
    },
    ast.RunPragma(item) => {
      let folded = ascii_fold(item.name)
      if folded == "foreign_keys" and item.argument != null {
        let expr = item.argument ?? ast.Literal(value.SqlNull)
        var wanted = true
        match expr {
          ast.Literal(value_item) => match value_item {
            value.SqlInt(number) => { wanted = number != 0 },
            value.SqlText(data) => { wanted = ascii_fold(data.decode_lossy()) == "on" or data.decode_lossy() == "1" },
            else => {},
          },
          ast.Column(reference) => {
            let word = ascii_fold(reference.name)
            wanted = word == "on" or word == "1" or word == "true"
          },
          else => {},
        }
        var next = connection
        if connection.state == transaction.AutoCommit {
          next.foreign_keys = wanted
        }
        Ok(NativeStep(result: StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: [], rows: []), connection: next))
      } else if folded == "defer_foreign_keys" or folded == "recursive_triggers" {
        let state = pragma.State(connection: connection, settings: pragma.decode(connection.pragmas))
        match pragma.execute(state, item) {
          Ok(run_value) => {
            var next = run_value.state.connection
            next.pragmas = pragma.encode(run_value.state.settings)
            Ok(NativeStep(result: StepResult(ok: true, code: 0, message: "", fields: [next.changes, next.last_rowid, next.total_changes], columns: run_value.cursor.columns, rows: rows_to_keys(run_value.cursor.rows)), connection: next))
          },
          Err(error) => {
            let result = StepResult(ok: false, code: failure.result_code(error).extended, message: native_message(error), fields: [], columns: [], rows: [])
            Ok(NativeStep(result: result, connection: connection))
          },
        }
      } else {
        let result = StepResult(ok: false, code: 1, message: "unsupported pragma in foreign key reference", fields: [], columns: [], rows: [])
        Ok(NativeStep(result: result, connection: connection))
      }
    },
    else => {
      let result = StepResult(ok: false, code: 1, message: "unsupported statement in foreign key reference", fields: [], columns: [], rows: [])
      Ok(NativeStep(result: result, connection: connection))
    },
  }
}

proc find_savepoint(frames: List[conn.SavepointFrame], name: Str) -> Int? {
  if name == "" {
    return null
  }
  var index = frames.len()
  while index > 0 {
    index -= 1
    if frames[index].name == name {
      let found: Int? = index
      return found
    }
  }
  null
}

pure rows_less(left: List[Str], right: List[Str]) -> Bool {
  var i = 0
  while i < left.len() and i < right.len() {
    if left[i] < right[i] { return true }
    if left[i] > right[i] { return false }
    i += 1
  }
  left.len() < right.len()
}

proc sorted_rows(rows: List[List[Str]]) -> List[List[Str]] {
  var out: List[List[Str]] = []
  for row in rows {
    var copy: List[Str] = []
    for cell in row { copy += [cell] }
    out += [copy]
  }
  var i = 1
  while i < out.len() {
    var j = i
    while j > 0 and rows_less(out[j], out[j - 1]) {
      let temp = out[j]
      out[j] = out[j - 1]
      out[j - 1] = temp
      j -= 1
    }
    i += 1
  }
  out
}

proc compare_row_keys(stats_in: Stats, label: Str, expected: List[List[Str]], actual: List[List[Str]]) -> Stats {
  var stats = check_int(stats_in, label + " row count", expected.len(), actual.len())
  let n = if expected.len() < actual.len() { expected.len() } else { actual.len() }
  var i = 0
  while i < n {
    let left = expected[i]
    let right = actual[i]
    let width = if left.len() < right.len() { left.len() } else { right.len() }
    stats = check_int(stats, label + f" row {i} width", left.len(), right.len())
    var j = 0
    while j < width {
      stats = check_text(stats, label + f" cell {i},{j}", left[j], right[j])
      j += 1
    }
    i += 1
  }
  stats
}

proc compare_statement(stats_in: Stats, label: Str, odb, connection: conn.Connection, saved_pages: Bytes, sql_text: Str) -> Result[PairReturn] {
  var stats = note_scenario(stats_in)
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null { return Err(failure.DbError.Misuse(message: "empty statement")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let has_returning = parsed_has_returning(parsed)
  let oracle = oracle_step(odb, sql_text, has_returning)?
  let native = native_step(connection, parsed)?
  let left = oracle
  let right = native.result
  stats = note_bool(stats, label + " outcome " + sql_text, left.ok == right.ok, f"ok={left.ok} code={left.code} msg={left.message}", f"ok={right.ok} code={right.code} msg={right.message}")
  if left.ok and right.ok {
    stats = check_int(stats, label + " column count " + sql_text, left.columns.len(), right.columns.len())
    let nc = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
    var j = 0
    while j < nc {
      stats = check_text(stats, label + f" column {j} " + sql_text, left.columns[j], right.columns[j])
      j += 1
    }
    stats = compare_row_keys(stats, label + " rows " + sql_text, left.rows, right.rows)
    stats = check_int(stats, label + " fields count " + sql_text, left.fields.len(), right.fields.len())
    let nf = if left.fields.len() < right.fields.len() { left.fields.len() } else { right.fields.len() }
    var f = 0
    while f < nf {
      stats = check_int(stats, label + f" field {f} " + sql_text, left.fields[f], right.fields[f])
      f += 1
    }
  } else if !left.ok and !right.ok {
    stats = check_int(stats, label + " error code " + sql_text, left.code, right.code)
    stats = check_text(stats, label + " error message " + sql_text, left.message, right.message)
  }
  if !right.ok {
    let after_pages = snapshot_pages(native.connection.snapshot)?
    stats = note_bool(stats, label + " snapshot unchanged " + sql_text, after_pages == saved_pages, "same pages", "changed pages")
  }
  Ok(PairReturn(stats: stats, connection: native.connection))
}

proc run_statements(stats_in: Stats, label: Str, odb, connection_in: conn.Connection, statements: List[Str]) -> Result[PairReturn] {
  var stats = stats_in
  var connection = connection_in
  var saved = snapshot_pages(connection.snapshot)?
  var index = 0
  while index < statements.len() {
    let step = compare_statement(stats, label + f" op{index}", odb, connection, saved, statements[index])?
    stats = step.stats
    connection = step.connection
    if step.stats.disagreements != 0 {
      return Ok(PairReturn(stats: stats, connection: connection))
    }
    saved = snapshot_pages(connection.snapshot)?
    index += 1
  }
  Ok(PairReturn(stats: stats, connection: connection))
}

proc compare_query(stats_in: Stats, label: Str, odb, ndb, sql_text: Str) -> Result[Stats] {
  var stats = stats_in
  let left = odb.query(sql_text)?
  let right = ndb.query(sql_text)?
  stats = check_int(stats, label + " query columns " + sql_text, left.columns.len(), right.columns.len())
  let nc = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
  var j = 0
  while j < nc {
    stats = check_text(stats, label + f" query column {j} " + sql_text, left.columns[j], right.columns[j])
    j += 1
  }
  stats = compare_row_keys(stats, label + " query " + sql_text, keys_from_sqlite_rows(left.rows), keys_from_sqlite_rows(right.rows))
  Ok(stats)
}

proc verify_database(stats_in: Stats, label: Str, odb, snapshot: cpage.Snapshot, native_path: Path, queries: List[Str]) -> Result[Stats] {
  var stats = stats_in
  materialize(snapshot, native_path)?
  let ndb = sqlite.open(native_path)?
  let check = ndb.query("PRAGMA integrity_check")?
  var first = ""
  if check.rows.len() > 0 {
    let dynamic: Any = check.rows[0][0]
    if dynamic is Str { first = dynamic }
  }
  let ok = check.rows.len() == 1 and first == "ok"
  stats = note_bool(stats, label + " integrity_check", ok, "ok (1 row)", f"{check.rows.len()} rows first {first}")
  for query in queries {
    stats = compare_query(stats, label, odb, ndb, query)?
  }
  let _ = ndb.close()?
  Ok(stats)
}

pure quote_ident(name: Str) -> Str {
  "\"" + name.replace("\"", with: "\"\"") + "\""
}

proc table_queries(specs: List[TableSpec]) -> List[Str] {
  var out: List[Str] = []
  for spec in specs {
    let quoted = quote_ident(spec.name)
    if spec.without_rowid {
      out += ["SELECT * FROM " + quoted]
    } else {
      out += ["SELECT rowid, * FROM " + quoted + " ORDER BY rowid"]
    }
  }
  out
}

proc scenario_checks(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE p(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id) ON DELETE CASCADE ON UPDATE CASCADE, note TEXT)",
    "CREATE TABLE r(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id) ON DELETE RESTRICT ON UPDATE RESTRICT)",
    "CREATE TABLE sn(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id) ON DELETE SET NULL ON UPDATE SET NULL)",
    "CREATE TABLE sd(id INTEGER PRIMARY KEY, pid INTEGER DEFAULT 2 REFERENCES p(id) ON DELETE SET DEFAULT)",
    "CREATE TABLE na(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id))",
    "CREATE TABLE cp(k TEXT COLLATE NOCASE UNIQUE, v TEXT)",
    "CREATE TABLE cc(id INTEGER PRIMARY KEY, fk TEXT REFERENCES cp(k))",
    "CREATE TABLE np(k TEXT COLLATE NOCASE UNIQUE, v TEXT)",
    "CREATE TABLE nc(id INTEGER PRIMARY KEY, fk TEXT REFERENCES np(k))",
    "CREATE TABLE pcomp(a INT, b INT, PRIMARY KEY(a,b))",
    "CREATE TABLE ccomp(id INTEGER PRIMARY KEY, ca INT, cb INT, FOREIGN KEY(ca,cb) REFERENCES pcomp(a,b) ON DELETE CASCADE)",
    "CREATE TABLE wrp(k TEXT PRIMARY KEY, v INT) WITHOUT ROWID",
    "CREATE TABLE wrc(id INTEGER PRIMARY KEY, fk TEXT REFERENCES wrp(k) ON DELETE CASCADE ON UPDATE CASCADE)",
    "CREATE TABLE selfn(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES selfn(id) ON DELETE CASCADE ON UPDATE CASCADE)",
    "CREATE TABLE selfr(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES selfr(id) ON DELETE RESTRICT ON UPDATE RESTRICT)",
    "CREATE TABLE selfna(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES selfna(id))",
    "CREATE TABLE multi(id INTEGER PRIMARY KEY, p1 INTEGER REFERENCES p(id) ON DELETE CASCADE, p2 INTEGER REFERENCES p(id) ON DELETE SET NULL)",
    "CREATE TABLE affp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE affc(id INTEGER PRIMARY KEY, pid TEXT REFERENCES affp(id))",
    "CREATE TABLE txtp(k TEXT UNIQUE)",
    "CREATE TABLE txtc(id INTEGER PRIMARY KEY, fk INTEGER REFERENCES txtp(k))",
    "CREATE TABLE badmiss(id INTEGER PRIMARY KEY, pid INT REFERENCES nosuch(id))",
    "CREATE TABLE cm(k TEXT)",
    "CREATE UNIQUE INDEX cm_k ON cm(k COLLATE NOCASE)",
    "CREATE TABLE cmc(id INTEGER PRIMARY KEY, fk TEXT REFERENCES cm(k))",
    "CREATE TABLE pu(k INT)",
    "CREATE TABLE puc(id INTEGER PRIMARY KEY, fk INT REFERENCES pu(k))",
    "CREATE TABLE desck(k INT, UNIQUE(k DESC))",
    "CREATE TABLE descc(id INTEGER PRIMARY KEY, fk INT REFERENCES desck(k))",
    "CREATE TABLE defp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE defc(id INTEGER PRIMARY KEY, pid INTEGER NOT NULL REFERENCES defp(id) ON DELETE SET NULL)",
    "CREATE TABLE up(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE uc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES up(id) ON UPDATE CASCADE ON DELETE CASCADE)",
    "CREATE TABLE diffp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE diffc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES diffp(id) ON DELETE CASCADE)",
    "INSERT INTO p VALUES(1,'a'),(2,'b'),(3,'c')",
    "INSERT INTO c VALUES(10,1,'c1'),(11,2,'c2')",
    "INSERT INTO r VALUES(20,1)",
    "INSERT INTO sn VALUES(30,2)",
    "INSERT INTO sd VALUES(40,1),(41,2)",
    "INSERT INTO na VALUES(50,1),(51,2)",
    "INSERT INTO cp VALUES('Abc','a'),('def','b')",
    "INSERT INTO cc VALUES(1,'aBC'),(2,'def')",
    "INSERT INTO np VALUES('Abc','a')",
    "INSERT INTO nc VALUES(1,'aBC')",
    "INSERT INTO pcomp VALUES(1,1),(1,2),(2,1)",
    "INSERT INTO ccomp VALUES(10,1,1),(11,1,2),(12,2,1)",
    "INSERT INTO wrp VALUES('p1',1),('p2',2)",
    "INSERT INTO wrc VALUES(1,'p1'),(2,'p2')",
    "INSERT INTO selfn VALUES(1,NULL),(2,1),(3,2)",
    "INSERT INTO selfr VALUES(1,1)",
    "INSERT INTO selfna VALUES(1,1),(2,1)",
    "INSERT INTO multi VALUES(60,1,2),(61,2,3)",
    "INSERT INTO affp VALUES(1)",
    "INSERT INTO affc VALUES(1,'01'),(2,'1.0')",
    "INSERT INTO txtp VALUES('1')",
    "INSERT INTO txtc VALUES(1,1)",
    "INSERT INTO desck VALUES(1)",
    "INSERT INTO descc VALUES(1,1)",
    "INSERT INTO defp VALUES(1)",
    "INSERT INTO defc VALUES(1,1)",
    "INSERT INTO up VALUES(1,'u1'),(2,'u2')",
    "INSERT INTO uc VALUES(10,1),(11,2)",
    "INSERT INTO diffp VALUES(1)",
    "INSERT INTO diffc VALUES(10,1)",
    "CREATE TABLE badcol(id INTEGER PRIMARY KEY, pid INT REFERENCES p(nope))",
  ]
  prepare_images(dir, "checks", setup, 4096)?
  let odb = sqlite.open(dir / "checks_oracle.db")?
  let _ = odb.execute("PRAGMA foreign_keys=ON")?
  let start_snapshot = source.open_quiescent(dir / "checks_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, true)
  let statements = [
    "INSERT INTO c VALUES(12, 99, 'orphan')",
    "INSERT OR IGNORE INTO c VALUES(13, 99, 'orphan')",
    "INSERT OR REPLACE INTO c VALUES(14, 99, 'orphan')",
    "INSERT OR FAIL INTO c VALUES(15, 99, 'orphan')",
    "INSERT INTO c VALUES(16, NULL, 'nullkey')",
    "INSERT INTO c VALUES(17, 3, 'ok')",
    "INSERT INTO p VALUES(4, 'd')",
    "INSERT INTO c VALUES(18, 4, 'ok2')",
    "UPDATE c SET pid = 77 WHERE id = 17",
    "UPDATE c SET pid = 4 WHERE id = 17",
    "UPDATE c SET note = 'changed' WHERE id = 17",
    "UPDATE c SET pid = pid WHERE id = 17",
    "DELETE FROM c WHERE id = 17",
    "DELETE FROM p WHERE id = 4",
    "INSERT INTO cc VALUES(3, 'ABC')",
    "INSERT INTO cc VALUES(4, 'missing')",
    "INSERT INTO nc VALUES(2, 'abc')",
    "INSERT INTO nc VALUES(3, 'ABC')",
    "INSERT INTO nc VALUES(4, 'def')",
    "INSERT INTO ccomp VALUES(13, 1, NULL)",
    "INSERT INTO ccomp VALUES(14, 2, 2)",
    "INSERT INTO ccomp VALUES(15, 1, 1)",
    "INSERT INTO wrc VALUES(3, 'p1')",
    "INSERT INTO wrc VALUES(4, 'nope')",
    "UPDATE wrp SET k = 'p1x' WHERE k = 'p1'",
    "DELETE FROM wrp WHERE k = 'p2'",
    "INSERT INTO affc VALUES(3, 1)",
    "INSERT INTO affc VALUES(4, 'x')",
    "INSERT INTO txtc VALUES(2, '1')",
    "INSERT INTO txtc VALUES(3, 2)",
    "INSERT INTO descc VALUES(2, 1)",
    "INSERT INTO descc VALUES(3, 2)",
    "INSERT INTO cmc VALUES(1, 'Abc')",
    "INSERT INTO puc VALUES(1, 1)",
    "INSERT INTO badmiss VALUES(1, 1)",
    "INSERT INTO badcol VALUES(1, 1)",
    "UPDATE badmiss SET id = 2 WHERE 0",
    "UPDATE badmiss SET pid = 1 WHERE 0",
    "DELETE FROM badmiss WHERE 0",
    "UPDATE p SET name = 'z' WHERE 0",
    "INSERT INTO p VALUES(10, 'j')",
    "INSERT INTO p VALUES(11, 'k'),(12, 'l')",
    "INSERT INTO p SELECT 13, 'm'",
    "DELETE FROM p WHERE 0",
    "UPDATE puc SET fk = 1 WHERE 0",
    "DELETE FROM puc WHERE 0",
    "UPDATE c SET pid = 1 WHERE id = 10",
    "DELETE FROM p WHERE id = 3",
    "INSERT INTO p VALUES(5, 'e')",
    "UPDATE p SET id = 6 WHERE id = 5",
  ]
  let ran = run_statements(stats, "checks", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["p", "c", "r", "sn", "sd", "na", "cp", "cc", "np", "nc", "pcomp", "ccomp", "wrp", "wrc", "selfn", "selfr", "selfna", "multi", "affp", "affc", "txtp", "txtc", "badmiss", "badcol", "cm", "cmc", "pu", "puc", "desck", "descc", "defp", "defc", "up", "uc", "diffp", "diffc"] {
    specs += [TableSpec(name: name, without_rowid: name == "wrp")]
  }
  stats = verify_database(stats, "checks", odb, ran.connection.snapshot, dir / "checks_verify.db", table_queries(specs))?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_actions(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE p(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE casc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id) ON DELETE CASCADE ON UPDATE CASCADE)",
    "CREATE TABLE setn(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id) ON DELETE SET NULL ON UPDATE SET NULL)",
    "CREATE TABLE setd(id INTEGER PRIMARY KEY, pid INTEGER DEFAULT 4 REFERENCES p(id) ON DELETE SET DEFAULT ON UPDATE SET DEFAULT)",
    "INSERT INTO p VALUES(1,'a'),(2,'b'),(3,'c'),(4,'d')",
    "INSERT INTO casc VALUES(10,1),(11,2)",
    "INSERT INTO setn VALUES(20,1),(21,2)",
    "INSERT INTO setd VALUES(30,1),(31,2)",
    "CREATE TABLE rp(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE rest(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES rp(id) ON DELETE RESTRICT ON UPDATE RESTRICT)",
    "INSERT INTO rp VALUES(1,'r1')",
    "INSERT INTO rest VALUES(40,1)",
    "CREATE TABLE nap(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE noact(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES nap(id) ON DELETE NO ACTION ON UPDATE NO ACTION)",
    "INSERT INTO nap VALUES(1,'n1')",
    "INSERT INTO noact VALUES(50,1)",
    "CREATE TABLE updp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE uniqchild(id INTEGER PRIMARY KEY, pid INTEGER UNIQUE REFERENCES updp(id) ON UPDATE CASCADE)",
    "INSERT INTO updp VALUES(1),(2)",
    "INSERT INTO uniqchild VALUES(1,1),(2,2)",
    "CREATE TABLE checkp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE checkchild(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES checkp(id) ON DELETE SET NULL, v INT CHECK(v > 0))",
    "INSERT INTO checkp VALUES(1)",
    "INSERT INTO checkchild VALUES(1,1,5)",
    "CREATE TABLE parent_c(a INTEGER, b INTEGER, PRIMARY KEY(a,b))",
    "CREATE TABLE child_c(id INTEGER PRIMARY KEY, ca INTEGER, cb INTEGER, FOREIGN KEY(ca,cb) REFERENCES parent_c(a,b) ON DELETE CASCADE ON UPDATE CASCADE)",
    "CREATE TABLE parent_cs(a INTEGER, b INTEGER, PRIMARY KEY(a,b))",
    "CREATE TABLE child_cs(id INTEGER PRIMARY KEY, ca INTEGER, cb INTEGER, FOREIGN KEY(ca,cb) REFERENCES parent_cs(a,b) ON DELETE SET NULL ON UPDATE SET NULL)",
    "INSERT INTO parent_c VALUES(1,1),(1,2),(2,1)",
    "INSERT INTO child_c VALUES(10,1,1),(11,1,2),(12,2,NULL)",
    "INSERT INTO parent_cs VALUES(1,1),(1,2)",
    "INSERT INTO child_cs VALUES(10,1,1),(11,1,2)",
    "CREATE TABLE node(id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES node(id) ON DELETE CASCADE ON UPDATE CASCADE, name TEXT)",
    "CREATE TABLE node_sn(id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES node_sn(id) ON DELETE SET NULL ON UPDATE SET NULL)",
    "CREATE TABLE node_na(id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES node_na(id))",
    "CREATE TABLE node_r(id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES node_r(id) ON DELETE RESTRICT ON UPDATE RESTRICT)",
    "CREATE TABLE tree(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES tree(id) ON DELETE CASCADE)",
    "INSERT INTO node VALUES(1,NULL,'root'),(2,1,'a'),(3,1,'b'),(4,2,'aa'),(5,3,'ba')",
    "INSERT INTO node_sn VALUES(1,NULL),(2,1),(3,2)",
    "INSERT INTO node_na VALUES(1,1),(2,1)",
    "INSERT INTO node_r VALUES(1,1)",
    "INSERT INTO tree VALUES(1,NULL),(2,1),(3,2),(4,3)",
    "CREATE TABLE wrp(k TEXT PRIMARY KEY, v TEXT) WITHOUT ROWID",
    "CREATE TABLE wrc(id INTEGER PRIMARY KEY, fk TEXT REFERENCES wrp(k) ON DELETE CASCADE ON UPDATE CASCADE)",
    "INSERT INTO wrp VALUES('p1','one'),('p2','two')",
    "INSERT INTO wrc VALUES(1,'p1'),(2,'p2')",
    "CREATE TABLE up(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE uc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES up(id) ON DELETE CASCADE ON UPDATE CASCADE)",
    "INSERT INTO up VALUES(1,'u1'),(2,'u2')",
    "INSERT INTO uc VALUES(10,1),(11,2)",
    "CREATE TABLE repl(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE replc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES repl(id) ON DELETE CASCADE)",
    "CREATE TABLE replna(id INTEGER PRIMARY KEY, name TEXT)",
    "CREATE TABLE replnac(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES replna(id))",
    "INSERT INTO repl VALUES(1,'r1'),(2,'r2')",
    "INSERT INTO replc VALUES(10,1)",
    "INSERT INTO replna VALUES(1,'n1'),(2,'n2')",
    "INSERT INTO replnac VALUES(10,1)",
    "CREATE TABLE fdp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE fdc(id INTEGER PRIMARY KEY, pid INTEGER DEFAULT 2 REFERENCES fdp(id) ON DELETE SET DEFAULT)",
    "INSERT INTO fdp VALUES(1)",
    "INSERT INTO fdc VALUES(1,1)",
    "CREATE TABLE nnp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE nnc(id INTEGER PRIMARY KEY, pid INTEGER NOT NULL REFERENCES nnp(id) ON DELETE SET NULL)",
    "INSERT INTO nnp VALUES(1)",
    "INSERT INTO nnc VALUES(1,1)",
  ]
  prepare_images(dir, "actions", setup, 4096)?
  let odb = sqlite.open(dir / "actions_oracle.db")?
  let _ = odb.execute("PRAGMA foreign_keys=ON")?
  let start_snapshot = source.open_quiescent(dir / "actions_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, true)
  let statements = [
    "DELETE FROM p WHERE id = 1",
    "UPDATE p SET id = 9 WHERE id = 2",
    "UPDATE p SET id = 9 WHERE id = 3",
    "DELETE FROM p WHERE id = 9",
    "DELETE FROM rp WHERE id = 1",
    "UPDATE rp SET id = 5 WHERE id = 1",
    "DELETE FROM nap WHERE id = 1",
    "DELETE FROM noact WHERE id = 50",
    "DELETE FROM nap WHERE id = 1",
    "UPDATE updp SET id = 2 WHERE id = 1",
    "UPDATE updp SET id = 3 WHERE id = 1",
    "DELETE FROM checkp WHERE id = 1",
    "DELETE FROM parent_c WHERE a = 1 AND b = 1",
    "INSERT INTO parent_c VALUES(1,1)",
    "UPDATE parent_c SET a = 5, b = 5 WHERE a = 1 AND b = 1",
    "DELETE FROM parent_cs WHERE a = 1 AND b = 1",
    "DELETE FROM node WHERE id = 2",
    "DELETE FROM node WHERE id = 1",
    "DELETE FROM node_sn WHERE id = 1",
    "DELETE FROM node_sn WHERE id = 2",
    "DELETE FROM node_na WHERE id = 1",
    "DELETE FROM node_na",
    "DELETE FROM node_r WHERE id = 1",
    "UPDATE node_r SET id = 2 WHERE id = 1",
    "DELETE FROM tree WHERE id = 1",
    "UPDATE wrp SET k = 'p1x' WHERE k = 'p1'",
    "DELETE FROM wrp WHERE k = 'p2'",
    "INSERT INTO up VALUES(1) ON CONFLICT(id) DO UPDATE SET id = 3",
    "DELETE FROM uc WHERE id = 11",
    "DELETE FROM up WHERE id = 2",
    "INSERT OR REPLACE INTO repl VALUES(1, 'new')",
    "INSERT INTO replc VALUES(11, 2)",
    "DELETE FROM repl WHERE id = 2",
    "INSERT OR REPLACE INTO repl VALUES(1, 'newer')",
    "INSERT OR REPLACE INTO replna VALUES(1, 'n1b')",
    "UPDATE p SET id = 1 WHERE id = 1",
    "INSERT INTO p VALUES(5, 'e')",
    "UPDATE setn SET pid = 2 WHERE id = 20",
    "DELETE FROM p WHERE id = 1",
    "DELETE FROM fdp WHERE id = 1",
    "DELETE FROM nnp WHERE id = 1",
  ]
  let ran = run_statements(stats, "actions", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["p", "casc", "setn", "setd", "rp", "rest", "nap", "noact", "updp", "uniqchild", "checkp", "checkchild", "parent_c", "child_c", "parent_cs", "child_cs", "node", "node_sn", "node_na", "node_r", "tree", "wrp", "wrc", "up", "uc", "repl", "replc", "replna", "replnac", "fdp", "fdc", "nnp", "nnc"] {
    specs += [TableSpec(name: name, without_rowid: name == "wrp")]
  }
  stats = verify_database(stats, "actions", odb, ran.connection.snapshot, dir / "actions_verify.db", table_queries(specs))?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_transactions(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE p(id INTEGER PRIMARY KEY)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id) ON DELETE CASCADE)",
    "CREATE TABLE d(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id))",
    "CREATE TABLE dp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE ddef(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES dp(id) DEFERRABLE INITIALLY DEFERRED, note TEXT)",
    "CREATE TABLE dcasc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES dp(id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED)",
    "CREATE TABLE dsetn(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES dp(id) ON DELETE SET NULL DEFERRABLE INITIALLY DEFERRED)",
    "CREATE TABLE drest(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES dp(id) ON DELETE RESTRICT)",
    "INSERT INTO p VALUES(1),(2)",
    "INSERT INTO d VALUES(20,1)",
    "INSERT INTO dp VALUES(1),(2),(3)",
    "INSERT INTO ddef VALUES(100,1,'a')",
    "INSERT INTO dcasc VALUES(110,1)",
    "INSERT INTO dsetn VALUES(120,1)",
    "INSERT INTO drest VALUES(130,2)",
  ]
  prepare_images(dir, "trans", setup, 4096)?
  let odb = sqlite.open(dir / "trans_oracle.db")?
  let _ = odb.execute("PRAGMA foreign_keys=ON")?
  let start_snapshot = source.open_quiescent(dir / "trans_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, true)
  let statements = [
    "BEGIN",
    "DELETE FROM p WHERE id = 1",
    "DELETE FROM d WHERE id = 20",
    "DELETE FROM p WHERE id = 1",
    "COMMIT",
    "BEGIN",
    "INSERT INTO ddef VALUES(101, 99, 'bad')",
    "COMMIT",
    "ROLLBACK",
    "INSERT INTO ddef VALUES(102, 99, 'bad')",
    "BEGIN",
    "INSERT INTO ddef VALUES(103, 99, 'bad')",
    "DELETE FROM ddef WHERE id = 103",
    "COMMIT",
    "BEGIN",
    "INSERT INTO ddef VALUES(104, 99, 'bad')",
    "COMMIT",
    "DELETE FROM ddef WHERE id = 104",
    "COMMIT",
    "BEGIN",
    "DELETE FROM dp WHERE id = 1",
    "COMMIT",
    "ROLLBACK",
    "BEGIN",
    "DELETE FROM dp WHERE id = 2",
    "ROLLBACK",
    "BEGIN",
    "DELETE FROM dp WHERE id = 1",
    "DELETE FROM ddef WHERE pid = 1",
    "COMMIT",
    "BEGIN",
    "UPDATE dp SET id = 1 WHERE id = 3",
    "COMMIT",
    "BEGIN",
    "INSERT INTO ddef VALUES(105, 99, 'bad')",
    "COMMIT",
    "ROLLBACK",
    "PRAGMA foreign_keys = OFF",
    "INSERT INTO ddef VALUES(106, 99, 'bad')",
    "PRAGMA foreign_keys = ON",
    "UPDATE ddef SET pid = 99 WHERE id = 106",
    "UPDATE ddef SET note = 'x' WHERE id = 106",
    "DELETE FROM ddef WHERE id = 106",
    "BEGIN",
    "PRAGMA foreign_keys = OFF",
    "INSERT INTO c VALUES(11, 77)",
    "COMMIT",
    "BEGIN",
    "INSERT INTO d VALUES(21, 77)",
    "COMMIT",
    "PRAGMA foreign_keys = OFF",
    "INSERT INTO c VALUES(13, 77)",
    "PRAGMA foreign_keys = ON",
    "UPDATE c SET pid = 77 WHERE id = 13",
    "DELETE FROM c WHERE id = 13",
    "BEGIN",
    "UPDATE dp SET id = 1 WHERE id = 1",
    "COMMIT",
  ]
  let ran = run_statements(stats, "trans", odb, connection, statements)?
  stats = ran.stats
  var specs: List[TableSpec] = []
  for name in ["p", "c", "d", "dp", "ddef", "dcasc", "dsetn", "drest"] {
    specs += [TableSpec(name: name, without_rowid: false)]
  }
  stats = verify_database(stats, "trans", odb, ran.connection.snapshot, dir / "trans_verify.db", table_queries(specs))?
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_check_database(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE p(id INTEGER PRIMARY KEY, k TEXT UNIQUE)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id))",
    "CREATE TABLE c2(id INTEGER PRIMARY KEY, k TEXT REFERENCES p(k))",
    "CREATE TABLE wr(k TEXT PRIMARY KEY, fk TEXT REFERENCES p(k)) WITHOUT ROWID",
    "INSERT INTO p VALUES(1, 'a'),(2, 'b')",
  ]
  prepare_images(dir, "checkdb", setup, 4096)?
  let base_path = dir / "checkdb_setup.db"
  let maker = sqlite.open(base_path)?
  let _ = maker.execute("PRAGMA foreign_keys = OFF")?
  let _ = maker.execute("INSERT INTO c VALUES(10, 1), (11, 99), (12, 98)")?
  let _ = maker.execute("INSERT INTO c2 VALUES(20, 'a'), (21, 'z')")?
  let _ = maker.execute("INSERT INTO wr VALUES('w1', 'missing')")?
  let _ = maker.close()?
  let image = base_path.read_bytes()?
  let oracle_path = dir / "checkdb_oracle.db"
  let native_path = dir / "checkdb_native.db"
  let _ = oracle_path.write(image)?
  let _ = native_path.write(image)?
  let odb = sqlite.open(oracle_path)?
  let _ = odb.execute("PRAGMA foreign_keys = ON")?
  let snapshot = source.open_quiescent(native_path)?
  let loaded = catalog.load(snapshot, limits())?
  let connection = new_connection(snapshot, loaded, true)
  let cat = catalog.load_catalog(connection.snapshot, limits())?
  let native_rows = foreign_key.check_database(connection.snapshot, cat, limits())?
  var native_keys: List[List[Str]] = []
  for item in native_rows {
    let rowid_text = if item.rowid != null { "i" + f"{item.rowid ?? 0}" } else { "n" }
    native_keys += [["t" + item.table, rowid_text, "t" + item.parent, "i" + f"{item.fkid}"]]
  }
  let oracle_check = odb.query("PRAGMA foreign_key_check")?
  let oracle_rows = keys_from_sqlite_rows(oracle_check.rows)
  stats = check_int(stats, "check_database columns", oracle_check.columns.len(), 4)
  stats = compare_row_keys(stats, "check_database rows", sorted_rows(oracle_rows), sorted_rows(native_keys))
  let commit_result = foreign_key.check_commit(connection.snapshot, connection.snapshot, cat, limits(), false)
  let commit_ok = match commit_result { Ok(_) => true, Err(_) => false }
  stats = note_bool(stats, "check_commit pre-existing violation ignored", commit_ok, "ok", "error")
  let _ = odb.close()?
  Ok(stats)
}

proc scenario_unsupported(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE p1(id INTEGER PRIMARY KEY)",
    "CREATE TABLE c1(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p1(id) ON DELETE CASCADE)",
    "CREATE TRIGGER c1_del AFTER DELETE ON c1 BEGIN SELECT 1; END",
    "INSERT INTO p1 VALUES(1)",
    "INSERT INTO c1 VALUES(10,1)",
    "CREATE TABLE p2(id INTEGER PRIMARY KEY)",
    "CREATE TABLE c2(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p2(id) ON UPDATE CASCADE)",
    "CREATE TRIGGER c2_upd AFTER UPDATE ON c2 BEGIN SELECT 1; END",
    "INSERT INTO p2 VALUES(1)",
    "INSERT INTO c2 VALUES(20,1)",
  ]
  prepare_images(dir, "unsup", setup, 4096)?
  let odb = sqlite.open(dir / "unsup_oracle.db")?
  let _ = odb.execute("PRAGMA foreign_keys=ON")?
  let start_snapshot = source.open_quiescent(dir / "unsup_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  var connection = new_connection(start_snapshot, loaded, true)
  var saved = snapshot_pages(connection.snapshot)?
  let cases = [
    RefusalCase(sql: "DELETE FROM p1 WHERE id = 1", feature: "trigger", message_part: "c1_del"),
    RefusalCase(sql: "UPDATE p2 SET id = 2 WHERE id = 1", feature: "trigger", message_part: "c2_upd"),
  ]
  for item in cases {
    let refused = check_refusal(stats, "unsup", connection, saved, item.sql, item.feature, item.message_part)?
    stats = refused.stats
    connection = refused.connection
    saved = snapshot_pages(connection.snapshot)?
  }
  let _ = odb.close()?
  Ok(stats)
}

proc check_refusal(stats_in: Stats, label: Str, connection: conn.Connection, saved_pages: Bytes, sql_text: Str, feature: Str, message_part: Str) -> Result[RefusalReturn] {
  var stats = note_scenario(stats_in)
  let maybe = parser.parse_next(sql_text, limits())?
  if maybe == null { return Err(failure.DbError.Misuse(message: "empty statement")) }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  var cause: failure.DbError = failure.DbError.Misuse(message: "unparsed refusal statement")
  match parsed.statement {
    ast.InsertRows(insert) => {
      match dml_conflict.run_insert(connection, insert, []) {
        Ok(_) => { cause = failure.DbError.Sql(message: "statement succeeded") },
        Err(error) => match error {
          dml_conflict.DmlFailure.Failed {connection: ignored, cause: inner} => { let _ = ignored; cause = inner },
        },
      }
    },
    ast.UpdateRows(update) => {
      match dml_conflict.run_update(connection, update, []) {
        Ok(_) => { cause = failure.DbError.Sql(message: "statement succeeded") },
        Err(error) => match error {
          dml_conflict.DmlFailure.Failed {connection: ignored, cause: inner} => { let _ = ignored; cause = inner },
        },
      }
    },
    ast.DeleteRows(deletion) => {
      match dml_update_delete.run_delete(connection, deletion, []) {
        Ok(_) => { cause = failure.DbError.Sql(message: "statement succeeded") },
        Err(error) => match error {
          dml_conflict.DmlFailure.Failed {connection: ignored, cause: inner} => { let _ = ignored; cause = inner },
        },
      }
    },
    else => { cause = failure.DbError.Sql(message: "unsupported refusal statement") },
  }
  match cause {
    failure.DbError.Unsupported {feature: actual_feature, message} => {
      stats = check_text(stats, label + " feature " + sql_text, feature, actual_feature)
      stats = note_bool(stats, label + " message names trigger " + sql_text, message.find(message_part) != null, message_part, message)
      stats = count_refusal(stats)
      let after_pages = snapshot_pages(connection.snapshot)?
      stats = note_bool(stats, label + " snapshot unchanged " + sql_text, after_pages == saved_pages, "same pages", "changed pages")
      Ok(RefusalReturn(stats: stats, connection: connection))
    },
    else => {
      stats = note_bool(stats, label + " refusal kind " + sql_text, false, "Unsupported " + feature, native_message(cause))
      Ok(RefusalReturn(stats: stats, connection: connection))
    },
  }
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state_in: Int, bound: Int) -> RandomDraw {
  let state = next_random(state_in)
  RandomDraw(value: state % bound, state: state)
}

proc scenario_random(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE p(id INTEGER PRIMARY KEY, v TEXT)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, p1 INTEGER REFERENCES p(id) ON DELETE CASCADE ON UPDATE CASCADE, p2 INTEGER REFERENCES p(id) ON DELETE SET NULL ON UPDATE SET NULL)",
    "CREATE TABLE kp(k TEXT PRIMARY KEY) WITHOUT ROWID",
    "CREATE TABLE kc(id INTEGER PRIMARY KEY, fk TEXT REFERENCES kp(k) ON DELETE CASCADE ON UPDATE CASCADE)",
    "CREATE TABLE self(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES self(id) ON DELETE CASCADE ON UPDATE CASCADE)",
    "INSERT INTO p VALUES(1,'a'),(2,'b'),(3,'c'),(4,'d')",
    "INSERT INTO c VALUES(10,1,2),(11,2,3),(12,3,NULL),(13,NULL,4)",
    "INSERT INTO kp VALUES('a'),('b')",
    "INSERT INTO kc VALUES(1,'a'),(2,'b')",
    "INSERT INTO self VALUES(1,NULL),(2,1),(3,2)",
  ]
  prepare_images(dir, "rand", setup, 4096)?
  let odb = sqlite.open(dir / "rand_oracle.db")?
  let _ = odb.execute("PRAGMA foreign_keys=ON")?
  let start_snapshot = source.open_quiescent(dir / "rand_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  var connection = new_connection(start_snapshot, loaded, true)
  var saved = snapshot_pages(connection.snapshot)?
  var state = 324508639
  var index = 0
  while index < 140 {
    let pick = draw_below(state, 100)
    state = pick.state
    let a = draw_below(state, 7)
    state = a.state
    let b = draw_below(state, 5)
    state = b.state
    let id1 = a.value + 1
    let id2 = b.value + 20
    let choice = pick.value
    var sql_text = ""
    if choice < 10 {
      sql_text = f"INSERT INTO p VALUES({id1 + 100}, 'n{a.value}')"
    } else if choice < 20 {
      sql_text = f"UPDATE p SET id = {id1 + 50} WHERE id = {id1}"
    } else if choice < 30 {
      sql_text = f"DELETE FROM p WHERE id = {id1}"
    } else if choice < 42 {
      sql_text = f"INSERT INTO c VALUES({id2 + 100}, {id1}, {b.value + 1})"
    } else if choice < 52 {
      sql_text = f"INSERT INTO c VALUES({id2 + 100}, NULL, {b.value + 1})"
    } else if choice < 62 {
      sql_text = f"UPDATE c SET p1 = {id1} WHERE id = {id2}"
    } else if choice < 70 {
      sql_text = f"UPDATE c SET p2 = {id1} WHERE id = {id2}"
    } else if choice < 78 {
      sql_text = f"DELETE FROM c WHERE id = {id2}"
    } else if choice < 84 {
      let word = if a.value % 2 == 0 { "a" } else { "b" }
      sql_text = f"INSERT INTO kc VALUES({b.value + 10}, '{word}')"
    } else if choice < 89 {
      let word = if b.value % 2 == 0 { "a" } else { "b" }
      sql_text = f"UPDATE kc SET fk = '{word}' WHERE id = 1"
    } else if choice < 93 {
      sql_text = f"DELETE FROM kc WHERE id = {b.value % 3 + 1}"
    } else if choice < 96 {
      sql_text = f"INSERT INTO self VALUES({b.value + 10}, {a.value + 1})"
    } else if choice < 98 {
      sql_text = f"UPDATE self SET id = {id1 + 20} WHERE id = {id1}"
    } else {
      sql_text = f"DELETE FROM self WHERE id = {id1}"
    }
    let step = compare_statement(stats, f"rand op{index}", odb, connection, saved, sql_text)?
    stats = step.stats
    connection = step.connection
    if step.stats.disagreements != 0 {
      return Ok(step.stats)
    }
    saved = snapshot_pages(connection.snapshot)?
    if index % 35 == 34 {
      let mid = verify_database(stats, f"rand mid{index}", odb, connection.snapshot, dir / f"rand_verify_{index}.db", ["SELECT * FROM p ORDER BY id", "SELECT * FROM c ORDER BY id", "SELECT * FROM kp ORDER BY k", "SELECT * FROM kc ORDER BY id", "SELECT * FROM self ORDER BY id"])?
      stats = mid
      if stats.disagreements != 0 {
        return Ok(stats)
      }
    }
    index += 1
  }
  stats = verify_database(stats, "rand", odb, connection.snapshot, dir / "rand_verify.db", ["SELECT * FROM p ORDER BY id", "SELECT * FROM c ORDER BY id", "SELECT * FROM kp ORDER BY k", "SELECT * FROM kc ORDER BY id", "SELECT * FROM self ORDER BY id"])?
  let _ = odb.close()?
  Ok(stats)
}

proc rows_match_keys(left: List[List[Str]], right: List[List[Str]]) -> Bool {
  if left.len() != right.len() { return false }
  var i = 0
  while i < left.len() {
    if left[i].len() != right[i].len() { return false }
    var j = 0
    while j < left[i].len() {
      if left[i][j] != right[i][j] { return false }
      j += 1
    }
    i += 1
  }
  true
}

proc check_negative_control(stats_in: Stats) -> Stats {
  let expected = sorted_rows([["i1", "ta"], ["i2", "tb"]])
  let equal = sorted_rows([["i2", "tb"], ["i1", "ta"]])
  let changed_value = sorted_rows([["i1", "ta"], ["i2", "tc"]])
  let changed_type = sorted_rows([["i1", "ta"], ["r2", "tb"]])
  let short = sorted_rows([["i1", "ta"]])
  let extra = sorted_rows([["i1", "ta"], ["i2", "tb"], ["i3", "tc"]])
  let caught = rows_match_keys(expected, equal) and !rows_match_keys(expected, changed_value) and !rows_match_keys(expected, changed_type) and !rows_match_keys(expected, short) and !rows_match_keys(expected, extra)
  assert caught, "a deliberately wrong expectation must be detected"
  let next = note_bool(stats_in, "negative control", caught, "caught", "missed")
  Stats(scenarios: next.scenarios, comparisons: next.comparisons, disagreements: next.disagreements, reported: next.reported, refusals: next.refusals, negative_checks: stats_in.negative_checks + 1)
}

proc scenario_defer_pragma(stats_in: Stats, dir: Path) -> Result[Stats] {
  var stats = stats_in
  let setup = [
    "CREATE TABLE p(id INTEGER PRIMARY KEY)",
    "CREATE TABLE c(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES p(id))",
    "CREATE TABLE dp(id INTEGER PRIMARY KEY)",
    "CREATE TABLE dc(id INTEGER PRIMARY KEY, pid INTEGER REFERENCES dp(id) DEFERRABLE INITIALLY DEFERRED)",
    "INSERT INTO p VALUES(1),(2)",
    "INSERT INTO c VALUES(10,1)",
    "INSERT INTO dp VALUES(1),(2)",
    "INSERT INTO dc VALUES(20,1)",
  ]
  prepare_images(dir, "defer", setup, 4096)?
  let odb = sqlite.open(dir / "defer_oracle.db")?
  let _ = odb.execute("PRAGMA foreign_keys=ON")?
  let start_snapshot = source.open_quiescent(dir / "defer_native.db")?
  let loaded = catalog.load(start_snapshot, limits())?
  let connection = new_connection(start_snapshot, loaded, true)
  let statements = [
    "PRAGMA defer_foreign_keys",
    "DELETE FROM p WHERE id = 1",
    "BEGIN",
    "PRAGMA defer_foreign_keys = ON",
    "PRAGMA defer_foreign_keys",
    "DELETE FROM p WHERE id = 1",
    "COMMIT",
    "PRAGMA defer_foreign_keys",
    "ROLLBACK",
    "PRAGMA defer_foreign_keys",
    "BEGIN",
    "PRAGMA defer_foreign_keys = ON",
    "DELETE FROM p WHERE id = 2",
    "DELETE FROM c WHERE pid = 2",
    "COMMIT",
    "PRAGMA defer_foreign_keys",
    "BEGIN",
    "PRAGMA defer_foreign_keys = 1",
    "DELETE FROM p WHERE id = 1",
    "PRAGMA defer_foreign_keys = 0",
    "COMMIT",
    "PRAGMA defer_foreign_keys",
    "BEGIN",
    "PRAGMA defer_foreign_keys = 1",
    "DELETE FROM dp WHERE id = 1",
    "COMMIT",
    "ROLLBACK",
    "PRAGMA defer_foreign_keys",
    "SAVEPOINT s1",
    "PRAGMA defer_foreign_keys = 1",
    "PRAGMA defer_foreign_keys",
    "DELETE FROM p WHERE id = 2",
    "RELEASE s1",
    "PRAGMA defer_foreign_keys",
    "ROLLBACK",
    "PRAGMA defer_foreign_keys",
    "SAVEPOINT s2",
    "PRAGMA defer_foreign_keys = 1",
    "ROLLBACK TO s2",
    "PRAGMA defer_foreign_keys",
    "RELEASE s2",
    "PRAGMA defer_foreign_keys",
    "BEGIN",
    "PRAGMA defer_foreign_keys = ON",
    "DELETE FROM c WHERE pid = 1",
    "COMMIT",
    "PRAGMA defer_foreign_keys",
    "PRAGMA recursive_triggers",
  ]
  let ran = run_statements(stats, "defer", odb, connection, statements)?
  stats = ran.stats
  let queries = [
    "SELECT id FROM p ORDER BY id",
    "SELECT id, pid FROM c ORDER BY id",
    "SELECT id FROM dp ORDER BY id",
    "SELECT id, pid FROM dc ORDER BY id",
  ]
  stats = verify_database(stats, "defer", odb, ran.connection.snapshot, dir / "defer_verify.db", queries)?
  let _ = odb.close()?
  Ok(stats)
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var stats = zero_stats()
  stats = scenario_checks(stats, dir)?
  stats = scenario_actions(stats, dir)?
  stats = scenario_transactions(stats, dir)?
  stats = scenario_defer_pragma(stats, dir)?
  stats = scenario_check_database(stats, dir)?
  stats = scenario_random(stats, dir)?
  stats = scenario_unsupported(stats, dir)?
  stats = check_negative_control(stats)
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference scenarios={stats.scenarios} comparisons={stats.comparisons} negative_control={stats.negative_checks} disagreements={stats.disagreements}"
  print "reference ok"
}
