##! Profiles one sqllogictest corpus file in-process, timing each statement and query and
##! reporting the slowest records with their labels so pathological patterns can be located.

use src.api.engine as engine
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.sql.parser as sql_parser
use dev.conformance.sqllogictest

type Timed = {index: Int, query: Bool, label: Str, sql: Str, elapsed_ms: Int, rows: Int}
type ExecOutcome = {connection: conn.Connection, rows: Int}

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

proc parse_one(sql_text: Str) -> Result[ast.Parsed, failure.DbError] {
  let maybe = sql_parser.parse_next(sql_text, limits())?
  if maybe == null {
    return Err(failure.DbError.Sql(message: "empty statement"))
  }
  Ok(maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: ""))
}

proc exec_sql(connection: conn.Connection, sql_text: Str) -> Result[ExecOutcome, failure.DbError] {
  let parsed = parse_one(sql_text)?
  let called = engine.execute(connection, parsed, [])?
  var count = 0
  let attempt = try {
    for row in called.cursor.rows { count += 1 }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(ExecOutcome(connection: called.connection, rows: count)),
    Err(error) => Err(to_db_error(error)),
  }
}

pure merge_timings(left: List[Timed], right: List[Timed]) -> List[Timed] {
  var merged: List[Timed] = []
  var i = 0
  var j = 0
  while i < left.len() and j < right.len() {
    if left[i].elapsed_ms <= right[j].elapsed_ms {
      merged += [left[i]]
      i += 1
    } else {
      merged += [right[j]]
      j += 1
    }
  }
  while i < left.len() { merged += [left[i]]; i += 1 }
  while j < right.len() { merged += [right[j]]; j += 1 }
  merged
}

pure sort_timings(items: List[Timed]) -> List[Timed] {
  if items.len() <= 1 { return items }
  let middle = items.len() / 2
  merge_timings(sort_timings(items[..middle]), sort_timings(items[middle..]))
}

pure clip(text: Str, limit: Int) -> Str {
  if text.byte_len() <= limit { return text }
  let raw = bytes.from_text(text)
  let cut = raw[..limit].utf8() ?? ""
  cut
}

proc main() {
  var file_arg = ""
  var start = 0
  var end = -1
  var slow = 10
  var label_filter = ""
  var budget_ms = -1
  var min_executed = 0
  var index = 0
  while index < args.len() {
    if args[index] == "--start" and index + 1 < args.len() {
      start = args[index + 1].parse_int() ?? 0
      index += 2
    } else if args[index] == "--end" and index + 1 < args.len() {
      end = args[index + 1].parse_int() ?? -1
      index += 2
    } else if args[index] == "--slow" and index + 1 < args.len() {
      slow = args[index + 1].parse_int() ?? 10
      index += 2
    } else if args[index] == "--budget-ms" and index + 1 < args.len() {
      budget_ms = args[index + 1].parse_int() ?? -1
      index += 2
    } else if args[index] == "--min-executed" and index + 1 < args.len() {
      min_executed = args[index + 1].parse_int() ?? 0
      index += 2
    } else if args[index] == "--label" and index + 1 < args.len() {
      label_filter = args[index + 1]
      index += 2
    } else if file_arg == "" {
      file_arg = args[index]
      index += 1
    } else {
      eprint f"corpus_profile: unknown argument: {args[index]}"
      exit 2
    }
  }
  if file_arg == "" {
    eprint "usage: corpus_profile.xsh FILE [--start N] [--end N] [--slow N] [--label PREFIX] [--budget-ms N] [--min-executed N]"
    exit 2
  }
  let parsed = sqllogictest.parse_file(fp"{file_arg}")?
  let records = parsed.records
  var connection = engine.open_memory(conn.OpenCreate, limits())?
  var timings: List[Timed] = []
  var total_ms = 0
  var executed = 0
  var statements_ms = 0
  var queries_ms = 0
  var record_index = 0
  while record_index < records.len() {
    let record = records[record_index]
    if record_index >= start and (end < 0 or record_index < end) {
      if label_filter == "" or record.label.starts_with(label_filter) {
        if record.kind == "statement" or record.kind == "query" {
          let started = time.monotonic() ?? 0
          let outcome = exec_sql(connection, record.sql)
          let elapsed = ((time.monotonic() ?? 0) - started) / 1000000
          var row_count = 0
          match outcome {
            Ok(done) => {
              connection = done.connection
              row_count = done.rows
              total_ms += elapsed
              executed += 1
              if record.kind == "statement" { statements_ms += elapsed } else { queries_ms += elapsed }
            },
            Err(_) => {
              total_ms += elapsed
              executed += 1
              if record.kind == "statement" { statements_ms += elapsed } else { queries_ms += elapsed }
            },
          }
          timings += [Timed(index: record_index, query: record.kind == "query", label: record.label, sql: clip(record.sql, 180), elapsed_ms: elapsed, rows: row_count)]
        }
      }
    } else if record_index < start and record.kind == "statement" {
      let outcome = exec_sql(connection, record.sql)
      match outcome {
        Ok(done) => { connection = done.connection },
        Err(_) => {},
      }
    }
    record_index += 1
  }
  let sorted = sort_timings(timings)
  var position = sorted.len()
  var shown = 0
  while position > 0 and shown < slow {
    position -= 1
    let item = sorted[position]
    print f"record={item.index} query={item.query} label={item.label} ms={item.elapsed_ms} rows={item.rows} sql={item.sql}"
    shown += 1
  }
  var status = "PASS"
  if budget_ms >= 0 and total_ms > budget_ms { status = "FAIL" }
  if executed < min_executed { status = "FAIL" }
  print f"corpus_profile file={file_arg} records={records.len()} executed={executed} statements_ms={statements_ms} queries_ms={queries_ms} total_ms={total_ms} budget_ms={budget_ms} min_executed={min_executed} status={status}"
  if status == "FAIL" { exit 1 }
  exit 0
}

main()
