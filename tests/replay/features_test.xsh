##! Native regression tests for the features the replay unit closes: partial and expression indexes, JSON functions over values, printf and format, CHECK expressions in DML, trigger-body SELECT over NEW and OLD, WITH on INSERT SELECT, DML subqueries, ATTACH ':memory:' with schema-qualified statements and PRAGMA database_list, each compared statement by statement with SQLite over in-memory connections.

use bytes
use fs
use path
use process
use dev.replay.clock as replay_clock
use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use sqlite

type Stats = {comparisons: Int, mismatches: Int, details: List[Str]}
type Outcome = {ok: Bool, code: Int, message: Str, columns: List[Str], rows: List[List[Str]], changes: Int, last_rowid: Int}
type NativeResult = {outcome: Outcome, connection: conn.Connection}
type Pair = {stats: Stats, connection: conn.Connection, columns: List[Str], rows: List[List[Str]]}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 100, compound_terms: 100, columns: 100, parameters: 100, trigger_depth: 10, dirty_pages: 1000, sort_rows: 1000)
}

pure zero() -> Stats {
  Stats(comparisons: 0, mismatches: 0, details: [])
}

proc note(stats_in: Stats, label: Str, ok: Bool, detail: Str) -> Stats {
  var stats = Stats(comparisons: stats_in.comparisons + 1, mismatches: stats_in.mismatches, details: stats_in.details)
  if !ok {
    stats.mismatches += 1
    if stats.details.len() < 24 {
      stats.details += [label + ": " + detail]
    }
  }
  stats
}

proc check_text(stats: Stats, label: Str, expected: Str, actual: Str) -> Stats {
  var ok = true
  if expected != actual { ok = false }
  note(stats, label, ok, f"expected [{expected}] actual [{actual}]")
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  var ok = true
  if expected != actual { ok = false }
  note(stats, label, ok, f"expected {expected} actual {actual}")
}

pure to_error(error: Error) -> failure.DbError {
  match error {
    failure.DbError.Sql {message} => failure.DbError.Sql(message: message),
    failure.DbError.Constraint {kind, message} => failure.DbError.Constraint(kind: kind, message: message),
    failure.DbError.Misuse {message} => failure.DbError.Misuse(message: message),
    failure.DbError.Unsupported {feature, message} => failure.DbError.Unsupported(feature: feature, message: message),
    failure.DbError.TooBig {message} => failure.DbError.TooBig(message: message),
    else => failure.DbError.Misuse(message: "unclassified stream error"),
  }
}

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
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
    failure.DbError.Locked {message} => message,
    failure.DbError.ReadOnly {message} => message,
    failure.DbError.Corrupt {message, ..} => message,
    failure.DbError.Full {message} => message,
    failure.DbError.Io {message, ..} => message,
    failure.DbError.ResourceLimit {message, ..} => message,
    else => "other error"
  }
}

pure oracle_message(message_in: Str) -> Str {
  let marker = "Error code "
  let at = message_in.find(marker)
  if at == null { return message_in }
  let rest = message_in.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let colon = rest.find(":")
  if colon == null { return rest }
  var tail = rest.byte_slice(offset: (colon ?? 0) + 1)
  if tail.starts_with(" ") { tail = tail.byte_slice(offset: 1) }
  let sep = tail.find(": ")
  if sep != null { tail = tail.byte_slice(offset: (sep ?? 0) + 2) }
  tail
}

pure oracle_code(message_in: Str) -> Int {
  let marker = "Error code "
  let at = message_in.find(marker)
  if at == null { return 0 }
  let rest = message_in.byte_slice(offset: (at ?? 0) + marker.byte_len())
  let colon = rest.find(":")
  if colon == null { return 0 }
  rest.byte_slice(offset: 0, length: colon ?? 0).parse_int() ?? 0
}

proc oracle_fields(odb) -> Result[List[Int]] {
  let answer = odb.query("SELECT changes(), last_insert_rowid()")?
  var out: List[Int] = []
  for cell in answer.rows[0] {
    let dynamic: Any = cell
    if dynamic is Int { out += [dynamic] } else { out += [0] }
  }
  Ok(out)
}

proc oracle_step(odb, sql_text: Str) -> Result[Outcome] {
  match odb.query(sql_text) {
    Ok(answer) => {
      let fields = oracle_fields(odb)?
      var rows: List[List[Str]] = []
      for row in answer.rows {
        var cells: List[Str] = []
        for cell in row { cells += [cell_key(cell)] }
        rows += [cells]
      }
      Ok(Outcome(ok: true, code: 0, message: "", columns: answer.columns, rows: rows, changes: fields[0], last_rowid: fields[1]))
    },
    Err(error) => {
      if error.message.find("query requires a statement with result columns") != null {
        match odb.execute(sql_text) {
          Ok(_) => {
            let fields = oracle_fields(odb)?
            Ok(Outcome(ok: true, code: 0, message: "", columns: [], rows: [], changes: fields[0], last_rowid: fields[1]))
          },
          Err(execute_error) => {
            let fields = oracle_fields(odb)?
            Ok(Outcome(ok: false, code: oracle_code(execute_error.message), message: oracle_message(execute_error.message), columns: [], rows: [], changes: fields[0], last_rowid: fields[1]))
          },
        }
      } else {
        let fields = oracle_fields(odb)?
        Ok(Outcome(ok: false, code: oracle_code(error.message), message: oracle_message(error.message), columns: [], rows: [], changes: fields[0], last_rowid: fields[1]))
      }
    },
  }
}

proc native_step(connection: conn.Connection, sql_text: Str) -> Result[NativeResult] {
  let maybe = parser.parse_next(sql_text, limits())?
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  match engine.step(connection, parsed, []) {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause: error} => {
        let outcome = Outcome(ok: false, code: failure.result_code(error).extended, message: error_text(error), columns: [], rows: [], changes: next.changes, last_rowid: next.last_rowid)
        Ok(NativeResult(outcome: outcome, connection: next))
      }
    },
    Ok(execution) => {
      var rows: List[List[Str]] = []
      var stream_error: failure.DbError? = null
      let attempt = try {
        for row in execution.cursor.rows {
          var cells: List[Str] = []
          for item in row { cells += [value_key(item)] }
          rows += [cells]
        }
        Ok(())
      }
      match attempt {
        Ok(_) => {},
        Err(error) => { stream_error = to_error(error) },
      }
      let updated = execution.connection
      if stream_error != null {
        let cause = stream_error ?? failure.DbError.Sql(message: "stream failed")
        let outcome = Outcome(ok: false, code: failure.result_code(cause).extended, message: error_text(cause), columns: [], rows: [], changes: updated.changes, last_rowid: updated.last_rowid)
        return Ok(NativeResult(outcome: outcome, connection: updated))
      }
      let outcome = Outcome(ok: true, code: 0, message: "", columns: execution.cursor.columns, rows: rows, changes: updated.changes, last_rowid: updated.last_rowid)
      Ok(NativeResult(outcome: outcome, connection: updated))
    },
  }
}

proc compare_step(stats_in: Stats, label: Str, odb, connection: conn.Connection, sql_text: Str) -> Result[Pair] {
  var stats = stats_in
  let oracle = oracle_step(odb, sql_text)?
  let native = native_step(connection, sql_text)?
  let left = oracle
  let right = native.outcome
  var same = true
  if left.ok != right.ok { same = false }
  stats = note(stats, label + " outcome " + sql_text, same, f"ok expected={left.ok} actual={right.ok} msg expected=[{left.message}] actual=[{right.message}]")
  if left.ok and right.ok {
    stats = check_int(stats, label + " columns " + sql_text, left.columns.len(), right.columns.len())
    let width = if left.columns.len() < right.columns.len() { left.columns.len() } else { right.columns.len() }
    var j = 0
    while j < width {
      stats = check_text(stats, label + f" column {j} " + sql_text, left.columns[j], right.columns[j])
      j += 1
    }
    stats = check_int(stats, label + " row count " + sql_text, left.rows.len(), right.rows.len())
    let rows = if left.rows.len() < right.rows.len() { left.rows.len() } else { right.rows.len() }
    var i = 0
    while i < rows {
      let lrow = left.rows[i]
      let rrow = right.rows[i]
      stats = check_int(stats, label + f" row {i} width " + sql_text, lrow.len(), rrow.len())
      let cells = if lrow.len() < rrow.len() { lrow.len() } else { rrow.len() }
      var k = 0
      while k < cells {
        stats = check_text(stats, label + f" cell {i},{k} " + sql_text, lrow[k], rrow[k])
        k += 1
      }
      i += 1
    }
  } else if !left.ok and !right.ok {
    stats = check_int(stats, label + " error code " + sql_text, left.code, right.code)
    stats = check_text(stats, label + " error message " + sql_text, left.message, right.message)
  }
  stats = check_int(stats, label + " changes " + sql_text, left.changes, right.changes)
  stats = check_int(stats, label + " last_rowid " + sql_text, left.last_rowid, right.last_rowid)
  Ok(Pair(stats: stats, connection: native.connection, columns: right.columns, rows: right.rows))
}

proc run_script(stats_in: Stats, label: Str, statements: List[Str]) -> Result[Stats] {
  var stats = stats_in
  let odb = sqlite.memory()?
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  for sql_text in statements {
    let pair = compare_step(stats, label, odb, connection, sql_text)?
    stats = pair.stats
    connection = pair.connection
  }
  let _ = odb.close()?
  Ok(stats)
}

proc finish(label: Str, stats: Stats) {
  for detail in stats.details {
    print f"replay feature mismatch {label}: {detail}"
  }
  assert stats.comparisons > 0, label + " compared nothing"
  assert stats.mismatches == 0, label + " has mismatches"
}

test replay_features_partial_and_expression_indexes {
  let statements = [
    "CREATE TABLE operations (id TEXT PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('new', 'rm')), name TEXT NOT NULL, result TEXT CHECK (result IN ('done', 'undone')), finished_ms INTEGER)",
    "CREATE UNIQUE INDEX one_open_operation ON operations (name) WHERE result IS NULL",
    "INSERT INTO operations VALUES ('op-1', 'new', 'box-one', NULL, NULL)",
    "INSERT INTO operations VALUES ('op-2', 'new', 'box-one', NULL, NULL)",
    "INSERT INTO operations VALUES ('op-3', 'new', 'box-one', NULL, NULL)",
    "INSERT INTO operations VALUES ('op-4', 'stop', 'box-one', NULL, NULL)",
    "UPDATE operations SET result = 'done', finished_ms = 4 WHERE id = 'op-1'",
    "INSERT INTO operations VALUES ('op-5', 'new', 'box-one', NULL, NULL)",
    "DELETE FROM operations WHERE id = 'op-2'",
    "SELECT id, result FROM operations ORDER BY id",
    "CREATE TABLE hosts (host_id TEXT PRIMARY KEY, retired_at_ms INTEGER, payload TEXT)",
    "ALTER TABLE hosts ADD COLUMN retired_reason TEXT",
    "CREATE INDEX hosts_active ON hosts (host_id) WHERE retired_at_ms IS NULL",
    "CREATE INDEX obs_trace ON hosts (json_extract(payload, '$.trace.traceId')) WHERE json_extract(payload, '$.trace.traceId') IS NOT NULL",
    "INSERT INTO hosts VALUES ('h1', NULL, '{\"trace\":{\"traceId\":\"t1\"}}'), ('h2', 5, '{\"trace\":{\"traceId\":\"t2\"}}'), ('h3', NULL, '{}')",
    "UPDATE hosts SET payload = '{\"trace\":{\"traceId\":\"t3\"}}' WHERE host_id = 'h1'",
    "UPDATE hosts SET retired_at_ms = 1 WHERE host_id = 'h2'",
    "UPDATE hosts SET retired_at_ms = NULL WHERE host_id = 'h2'",
    "DELETE FROM hosts WHERE host_id = 'h1'",
    "CREATE TABLE u (a INT, b INT, PRIMARY KEY(a, b)) WITHOUT ROWID",
    "CREATE INDEX ui ON u(a+b)",
    "INSERT INTO u VALUES (1,2),(2,1)",
    "UPDATE u SET b = 3 WHERE a = 1",
    "DELETE FROM u WHERE a = 2",
    "CREATE TABLE eu (id INTEGER PRIMARY KEY, s TEXT)",
    "CREATE UNIQUE INDEX eu_lower ON eu(lower(s))",
    "INSERT INTO eu VALUES (1, 'A')",
    "INSERT INTO eu VALUES (2, 'a')",
    "INSERT INTO eu VALUES (3, 'B')",
    "CREATE TABLE pu (a INT, b INT)",
    "CREATE UNIQUE INDEX pu_partial ON pu(a) WHERE b IS NULL",
    "INSERT INTO pu VALUES (1, NULL)",
    "INSERT INTO pu VALUES (1, NULL)",
    "INSERT INTO pu VALUES (1, 5)",
    "CREATE INDEX badsub ON eu(s) WHERE s IN (SELECT s FROM eu)",
    "CREATE INDEX badexpr ON eu(nosuchfn(s))",
    "CREATE INDEX badnd ON eu(s) WHERE random() > 0",
    "CREATE INDEX baddate ON eu(date('now'))",
    "CREATE INDEX badagg ON eu(count(*))",
    "CREATE INDEX badexpr_sub ON eu((SELECT 1))",
    "PRAGMA integrity_check",
    "PRAGMA integrity_check(u)",
    "PRAGMA integrity_check(hosts)",
    "SELECT * FROM operations ORDER BY id",
    "SELECT * FROM hosts ORDER BY host_id",
    "SELECT * FROM u ORDER BY a, b",
    "SELECT * FROM eu ORDER BY id",
    "SELECT * FROM pu ORDER BY a, b",
  ]
  let stats = run_script(zero(), "indexes", statements)?
  finish("indexes", stats)
}

test replay_features_json_functions {
  let statements = [
    "SELECT json_extract('{\"a\":1}', '$.a'), json_extract('{\"a\":[1,2]}', '$.a'), json_extract('{\"a\":1}', '$.b'), json_extract('{\"a\":null}', '$.a')",
    "SELECT '{\"a\":1}' ->> 'a', '{\"a\":\"x\"}' ->> '$.a', '{\"a\":1}' ->> '$.b', json_extract('{\"a\":{\"b\":2}}', '$.a')",
    "SELECT json_type('{\"a\":1}'), json_type('{\"a\":[1]}', '$.a')",
    "SELECT json_array(1, 'x', NULL, 1.5), json_object('a', 1), json_valid('{\"a\":1}'), json_valid('{a:1}', 2), json_valid('')",
    "SELECT json_array(json('{\"a\":1}')), json_array('{\"a\":1}')",
    "SELECT json_array(COALESCE(json('[1]'), 'x')), json_array(CASE WHEN 1 THEN json('[1]') ELSE 'x' END)",
    "SELECT json_set('{}', '$.a', 1), json_remove('{\"a\":1,\"b\":2}', '$.a'), json_patch('{}', '{\"a\":1}')",
    "SELECT json_extract('{\"a\":1}')",
    "SELECT json_array(1) OVER ()",
    "SELECT json_extract('{}', 'bad')",
    "SELECT json_group_array(value), json_group_object(key, value) FROM json_each('{\"a\":1,\"b\":2}')",
    "SELECT key, value, type, atom, fullkey, path FROM json_each('{\"a\":1,\"b\":[2,3]}')",
    "CREATE TABLE docs (id INTEGER PRIMARY KEY, body TEXT CHECK (json_valid(body)))",
    "INSERT INTO docs VALUES (1, '{\"x\":1}')",
    "INSERT INTO docs VALUES (2, 'not json')",
    "UPDATE docs SET body = '{bad}' WHERE id = 1",
    "SELECT json_array(body) FROM docs ORDER BY id",
  ]
  let stats = run_script(zero(), "json", statements)?
  finish("json", stats)
  let connection = engine.open_memory(conn.OpenCreate, limits())?
  let refused = native_step(connection, "SELECT jsonb('{}')")?
  assert !refused.outcome.ok and refused.outcome.message == "unsupported: json function", "jsonb is refused by name"
  let insert_refused = native_step(refused.connection, "SELECT json_insert('{}', '$.a', 1)")?
  assert !insert_refused.outcome.ok and insert_refused.outcome.message == "unsupported: json function", "json_insert is refused by name"
}

test replay_features_printf_and_format {
  let statements = [
    "SELECT printf('r%02d', 5), format('%x', 255)",
    "SELECT printf('%s %d %.2f', 'a', 3, 1.5)",
    "SELECT printf('%q', 'a''b'), printf('%Q', 'a''b'), printf('%w', 'a\"b')",
    "SELECT printf('%.3s', 'abcdef'), printf('%5d|%-5d|%+d', 42, 42, 42)",
    "SELECT printf('%c', 65), printf('%%'), printf(NULL), printf('%d', NULL), printf('%d', 'abc')",
    "SELECT printf('%lld', 9007199254740993), printf('%g', 0.0001), printf('%!g', 1.5)",
    "SELECT printf('%y', 1), printf('abc%T')",
    "SELECT printf('%u', -1), printf('%x', -1), printf('%o', -1)",
    "SELECT printf('%r', 1), printf('%r', 2), printf('%r', 3), printf('%r', 4), printf('%r', 11), printf('%r', 111), printf('%r', -1)",
    "SELECT printf('%g', 1e300), printf('%e', 1.5), printf('%.3E', 12345.678)",
    "SELECT printf('%#x %#o %#X %#x', 255, 8, 255, 0)",
    "SELECT printf('%05d|%-5d|% 5d|%+5d', -3, 3, 3, 3)",
    "SELECT printf('%,d', 1234567), printf('%n', 1), printf('%p', 1)",
    "SELECT printf('%.3c', 'a'), printf('%5.3c', 'a'), printf('%-5c', 'a')",
    "SELECT printf('%#f', -0.0), printf('%#.0f', -0.0), printf('%#f', -0.0001)",
    "SELECT printf('%.0f', 0.5), printf('%.0f', 1.5), printf('%.2f', 2.675)",
    "SELECT printf('%s', char(0)), printf('%q', char(0)), length(printf('%c', 'ab'))",
    "SELECT printf('%*d', 5, 42), printf('%.*f', 2, 3.14159), printf('%-*.*s', 8, 3, 'abcdef')",
    "SELECT printf('%js', 'a\"b'), printf('%J', 'a\"b'), printf('%j', 'x')",
    "SELECT printf('%!s', 'héllo'), printf('%!.2s', 'héllo'), printf('%!5s', 'ab')",
    "SELECT printf('%.20f', 0.1), printf('%.17g', 0.1)",
    "SELECT printf('%,f', 1234567.5), printf('%,e', 12345.0), printf('%,g', 1234567.0)",
    "SELECT printf('%.0d', 0), printf('%#.0o', 0), printf('%10.4x', 255), printf('%010x', 255)",
    "SELECT printf('%2000000000d', 1)",
    "SELECT printf()",
    "SELECT format(NULL)",
  ]
  let stats = run_script(zero(), "printf", statements)?
  finish("printf", stats)
}

test replay_features_dml_subqueries_and_with {
  let statements = [
    "CREATE TABLE u(id TEXT PRIMARY KEY, name TEXT)",
    "CREATE TABLE s(id TEXT PRIMARY KEY, uid TEXT, status TEXT)",
    "INSERT INTO u VALUES ('u1','a'),('u2','b')",
    "INSERT INTO s VALUES ('s1','u1','pending'),('s2','u2','done')",
    "DELETE FROM s WHERE uid = (SELECT id FROM u WHERE name = 'a')",
    "SELECT count(*) FROM s",
    "DELETE FROM s WHERE id IN (SELECT id FROM s WHERE status = 'done')",
    "UPDATE u SET name = (SELECT 'z' || count(*) FROM s) WHERE id = 'u2'",
    "SELECT id, name FROM u ORDER BY id",
    "DELETE FROM s WHERE EXISTS (SELECT 1 FROM u WHERE u.id = s.uid)",
    "SELECT id FROM u WHERE id IN (SELECT uid FROM s WHERE status = 'pending' AND s.uid = u.id)",
    "INSERT INTO s VALUES ('s3','u1','x')",
    "UPDATE s SET status = 'y' WHERE id = (SELECT 's3')",
    "DELETE FROM s WHERE id = (SELECT 's3') RETURNING (SELECT 1)",
    "CREATE TABLE n(i INT PRIMARY KEY, v TEXT)",
    "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 4) INSERT INTO n SELECT i, printf('v%02d', i) FROM c",
    "SELECT i, v FROM n ORDER BY i",
    "INSERT INTO n VALUES (5, 'v') ON CONFLICT(i) DO UPDATE SET v = (SELECT 'w' || count(*) FROM n)",
    "INSERT INTO n VALUES (5, 'v') ON CONFLICT(i) DO UPDATE SET v = excluded.v WHERE i IN (SELECT i FROM n WHERE i = 5)",
    "INSERT INTO n VALUES ((SELECT 6), (SELECT 'six'))",
    "WITH c AS (SELECT 9 AS i, 'nine' AS v) INSERT INTO n SELECT i, v FROM c",
    "SELECT i, v FROM n ORDER BY i",
    "UPDATE n SET v = 'zz' WHERE i IN (SELECT i FROM n WHERE i > 5)",
    "DELETE FROM n WHERE i = (SELECT 99)",
    "SELECT count(*) FROM n",
  ]
  let stats = run_script(zero(), "dml", statements)?
  finish("dml", stats)
}

test replay_features_trigger_bodies {
  let statements = [
    "CREATE TABLE t(id INTEGER PRIMARY KEY, x INT, y TEXT)",
    "CREATE TABLE log(msg TEXT)",
    "CREATE TRIGGER tr_case AFTER INSERT ON t BEGIN SELECT CASE WHEN NEW.x > 5 THEN RAISE(ABORT, 'too big') END; END",
    "INSERT INTO t VALUES (1, 10, 'a')",
    "INSERT INTO t VALUES (2, 1, 'b')",
    "CREATE TRIGGER tr_from AFTER INSERT ON t BEGIN INSERT INTO log SELECT 'x=' || x FROM t WHERE id = NEW.id; INSERT INTO log SELECT (SELECT count(*) FROM t WHERE id = NEW.id); SELECT CASE WHEN (SELECT count(*) FROM t WHERE id = NEW.id) > 0 THEN RAISE(IGNORE) END; END",
    "INSERT INTO t VALUES (3, 2, 'c')",
    "SELECT count(*) FROM t",
    "SELECT msg FROM log ORDER BY msg",
    "CREATE TABLE audit(id INT, old_x INT, new_x INT)",
    "CREATE TRIGGER tr_upd AFTER UPDATE OF x ON t BEGIN INSERT INTO audit SELECT NEW.id, OLD.x, NEW.x FROM t WHERE id = NEW.id; END",
    "UPDATE t SET x = 7 WHERE id = 2",
    "SELECT * FROM audit ORDER BY id",
    "CREATE TABLE receipts(seq INTEGER PRIMARY KEY, id TEXT, n INTEGER NOT NULL DEFAULT 0)",
    "CREATE TABLE tasks(id TEXT PRIMARY KEY, status TEXT)",
    "CREATE TRIGGER tasks_skip BEFORE INSERT ON tasks BEGIN UPDATE receipts SET n = n + 1 WHERE id = NEW.id; SELECT CASE WHEN changes() > 0 THEN RAISE(IGNORE) END; END",
    "INSERT INTO receipts(id) VALUES ('a')",
    "INSERT INTO tasks VALUES ('a', 'open')",
    "INSERT INTO tasks VALUES ('a', 'open')",
    "SELECT n FROM receipts",
    "SELECT count(*) FROM tasks",
  ]
  let stats = run_script(zero(), "triggers", statements)?
  finish("triggers", stats)
}

test replay_features_attach_and_database_list {
  let statements = [
    "PRAGMA database_list",
    "ATTACH DATABASE ':memory:' AS states",
    "PRAGMA database_list",
    "CREATE TABLE states.r2CombinedStorage (bucketName TEXT, usageReportTimestamp TEXT, payloadSizeBytes INTEGER, objectCount INTEGER)",
    "INSERT INTO states.r2CombinedStorage VALUES ('synthetic-bucket', '2026-01-01', 10, 1)",
    "SELECT bucketName, objectCount FROM states.r2CombinedStorage",
    "UPDATE states.r2CombinedStorage SET objectCount = 2 WHERE bucketName = 'synthetic-bucket'",
    "DELETE FROM states.r2CombinedStorage WHERE objectCount < 0",
    "SELECT count(*) FROM states.r2CombinedStorage",
    "ATTACH DATABASE ':memory:' AS other",
    "CREATE TABLE other.notes (id INTEGER PRIMARY KEY, body TEXT)",
    "INSERT INTO other.notes VALUES (1, 'attached')",
    "SELECT body FROM other.notes",
    "ATTACH DATABASE ':memory:' AS states",
    "ATTACH DATABASE ':memory:' AS main",
    "ATTACH DATABASE ':memory:' AS temp",
    "DETACH DATABASE states",
    "PRAGMA database_list",
    "DETACH DATABASE states",
    "DETACH DATABASE main",
    "SELECT * FROM states.r2CombinedStorage",
    "SELECT count(*) FROM other.notes",
    "BEGIN",
    "CREATE TABLE other.temp_table (x INT)",
    "INSERT INTO other.temp_table VALUES (1)",
    "ROLLBACK",
    "SELECT count(*) FROM other.notes",
    "SELECT * FROM other.temp_table",
    "SELECT 1 FROM main.sqlite_schema LIMIT 0",
  ]
  let stats = run_script(zero(), "attach", statements)?
  finish("attach", stats)
}

type PinCase = {label: Str, sql: Str, expected: Str, rewrites: Int}
type CapturedRun = {stats: Stats, columns: List[Str], rows: List[List[Str]]}
type RunnerRun = {code: Int, output: Str}

proc check_pin(stats_in: Stats, item: PinCase) -> Stats {
  let result = replay_clock.pin_clock(item.sql)
  var stats = check_text(stats_in, "pin " + item.label + " text", item.expected, result.text)
  stats = check_int(stats, "pin " + item.label + " rewrites", item.rewrites, result.rewrites)
  stats
}

proc run_script_capture(stats_in: Stats, label: Str, statements: List[Str]) -> Result[CapturedRun] {
  var stats = stats_in
  let odb = sqlite.memory()?
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  var columns: List[Str] = []
  var rows: List[List[Str]] = []
  for sql_text in statements {
    let pair = compare_step(stats, label, odb, connection, sql_text)?
    stats = pair.stats
    connection = pair.connection
    columns = pair.columns
    rows = pair.rows
  }
  let _ = odb.close()?
  Ok(CapturedRun(stats: stats, columns: columns, rows: rows))
}

proc rows_key(rows: List[List[Str]]) -> Str {
  var lines: List[Str] = []
  for row in rows {
    lines += [row.join("|")]
  }
  lines.join(";")
}

proc run_replay_runner(arguments: List[Str]) -> Result[RunnerRun] {
  var argv: List[Str] = [".work/tools/xsh", "dev/replay/run.xsh"]
  for item in arguments {
    argv += [item]
  }
  let command = process.command_argv(p".work/tools/xsh", argv)
  let captured = process.capture(command)?
  let stdout = captured.stdout.utf8()?
  let stderr = captured.stderr.utf8()?
  Ok(RunnerRun(code: captured.status.exit_code() ?? -1, output: stdout + stderr))
}

test replay_features_clock_pinning_rewrites {
  let pinned = "2026-01-01 00:00:00"
  let quoted = "'" + pinned + "'"
  let cases: List[PinCase] = [
    PinCase(label: "now", sql: "SELECT datetime('now')", expected: f"SELECT datetime({quoted})", rewrites: 1),
    PinCase(label: "now-case-modifier", sql: "SELECT datetime('NOW', '+10 minutes')", expected: f"SELECT datetime({quoted}, '+10 minutes')", rewrites: 1),
    PinCase(label: "unixepoch-strftime", sql: "SELECT unixepoch('now'), strftime('%s','now')", expected: f"SELECT unixepoch({quoted}), strftime('%s',{quoted})", rewrites: 2),
    PinCase(label: "defaults", sql: "CREATE TABLE t (a TEXT DEFAULT (datetime('now')), b TEXT DEFAULT CURRENT_TIMESTAMP, c TEXT DEFAULT CURRENT_DATE, d TEXT DEFAULT CURRENT_TIME)", expected: f"CREATE TABLE t (a TEXT DEFAULT (datetime({quoted})), b TEXT DEFAULT {quoted}, c TEXT DEFAULT '2026-01-01', d TEXT DEFAULT '00:00:00')", rewrites: 4),
    PinCase(label: "zero-arg", sql: "SELECT datetime(), date(), time(), julianday(), unixepoch(), strftime('%s')", expected: f"SELECT datetime({quoted}), date({quoted}), time({quoted}), julianday({quoted}), unixepoch({quoted}), strftime('%s', {quoted})", rewrites: 6),
    PinCase(label: "timediff", sql: "SELECT timediff('now', CURRENT_TIMESTAMP)", expected: f"SELECT timediff({quoted}, {quoted})", rewrites: 2),
    PinCase(label: "subsec-time-value", sql: "SELECT datetime('subsec'), datetime('now','subsec')", expected: f"SELECT datetime({quoted}), datetime({quoted},'subsec')", rewrites: 2),
    PinCase(label: "data-now", sql: "INSERT INTO t VALUES ('now')", expected: "INSERT INTO t VALUES ('now')", rewrites: 0),
    PinCase(label: "data-default", sql: "CREATE TABLE t (a TEXT DEFAULT 'now')", expected: "CREATE TABLE t (a TEXT DEFAULT 'now')", rewrites: 0),
    PinCase(label: "quoted-identifiers", sql: "SELECT 'now', \"current_time\", [current_date], 'CURRENT_TIMESTAMP' FROM t", expected: "SELECT 'now', \"current_time\", [current_date], 'CURRENT_TIMESTAMP' FROM t", rewrites: 0),
    PinCase(label: "table-named-date", sql: "CREATE TABLE date (a TEXT DEFAULT 'now')", expected: "CREATE TABLE date (a TEXT DEFAULT 'now')", rewrites: 0),
    PinCase(label: "comments", sql: "SELECT 1 -- datetime('now')\n/* CURRENT_TIMESTAMP */", expected: "SELECT 1 -- datetime('now')\n/* CURRENT_TIMESTAMP */", rewrites: 0),
    PinCase(label: "zero-arg-strftime", sql: "SELECT strftime()", expected: "SELECT strftime()", rewrites: 0),
    PinCase(label: "padded-now", sql: "SELECT datetime(' now ')", expected: "SELECT datetime(' now ')", rewrites: 0),
    PinCase(label: "index-expression", sql: "CREATE INDEX i ON t(date('now')) WHERE date(x) = 'now'", expected: f"CREATE INDEX i ON t(date({quoted})) WHERE date(x) = 'now'", rewrites: 1),
  ]
  var stats = zero()
  for item in cases {
    stats = check_pin(stats, item)
  }
  finish("clock-rewrites", stats)
}

test replay_features_clock_pinning_determinism {
  let raw: List[Str] = [
    "CREATE TABLE t (id INTEGER PRIMARY KEY, at TEXT DEFAULT (datetime('now')), due TEXT DEFAULT (datetime('now', '+10 days')), note TEXT DEFAULT 'now')",
    "INSERT INTO t(id) VALUES (1)",
    "SELECT id, at, due, note, CURRENT_TIMESTAMP, CURRENT_TIME, CURRENT_DATE, unixepoch('now'), strftime('%s','now') FROM t",
  ]
  let pinned: List[Str] = [replay_clock.pin_clock(item).text for item in raw]
  let first = run_script_capture(zero(), "clock", pinned)?
  let second = run_script_capture(zero(), "clock", pinned)?
  assert first.stats.mismatches == 0, "pinned clock run mismatched oracle"
  assert second.stats.mismatches == 0, "second pinned clock run mismatched oracle"
  let expected = "i1|t323032362d30312d30312030303a30303a3030|t323032362d30312d31312030303a30303a3030|t6e6f77|t323032362d30312d30312030303a30303a3030|t30303a30303a3030|t323032362d30312d3031|i1767225600|t31373637323235363030"
  var stats = zero()
  stats = check_text(stats, "pinned rows across runs", rows_key(first.rows), rows_key(second.rows))
  stats = check_text(stats, "pinned rows expected", expected, rows_key(first.rows))
  stats = check_int(stats, "pinned run comparisons", first.stats.comparisons, second.stats.comparisons)
  finish("clock-determinism", stats)
}

test replay_features_clock_runner_gate {
  let base = p".work/tmp"
  base.mkdir()?
  let temp = fs.tempdir_in(base)?
  defer { temp.close()? }
  let dir = path.absolute(temp.host_path()?)? 
  let clean_path = dir / "clock.sql"
  clean_path.write_atomic("CREATE TABLE t (id INTEGER PRIMARY KEY, at TEXT DEFAULT (datetime('now')));\nINSERT INTO t(id) VALUES (1);\nSELECT id, at, CURRENT_TIMESTAMP, CURRENT_DATE FROM t;\n")?
  let first = run_replay_runner(["--strict", dir.display()])?
  let second = run_replay_runner(["--strict", dir.display()])?
  assert first.code == 0, f"pinned clock replay failed strict: {first.output}"
  assert second.code == 0, f"second pinned clock replay failed strict: {second.output}"
  assert first.output == second.output, "pinned clock replay output changed between runs"
  assert first.output.find("clock=pinned") != null, "pinned replay reports clock=pinned"
  assert first.output.find("replay strict: PASS") != null, "pinned replay passes strict"
  let diverge_dir = dir / "diverge"
  diverge_dir.mkdir()?
  (diverge_dir / "clock_diverges.sql").write_atomic("CREATE TABLE t (id INTEGER PRIMARY KEY, at TEXT DEFAULT (datetime('now')));\nINSERT INTO t(id) VALUES (1);\nSELECT id, hex(randomblob(32)) FROM t;\n")?
  let diverged = run_replay_runner(["--strict", diverge_dir.display()])?
  assert diverged.code != 0, "divergent pinned-clock replay must fail strict"
  assert diverged.output.find("clock=pinned") != null, "divergent pinned replay still reports clock=pinned"
  assert diverged.output.find("replay strict: FAILED") != null, "divergent pinned replay reports strict failure"
  assert diverged.output.find("divergent") != null, "divergent pinned replay is classified divergent"
}
