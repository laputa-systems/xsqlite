use bytes
use io
use time
use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.transaction
use src.contracts.value
use src.rel.expr as rel_expr
use src.rel.functions.date
use src.rel.functions.scalar
use src.rel.value.arithmetic
use src.rel.value.number
use src.sql.parser

const MAX_LINE_BYTES = 1048576
const MAX_CONNECTIONS = 32
const MAX_CONNECTION_NAME = 64
const MAX_FIELDS = 4096
const MAX_BINDINGS = 2048
const READ_CHUNK = 65536

const UNIMPLEMENTED_FUNCTIONS: List[Str] = [
  "count", "sum", "total", "avg", "group_concat", "string_agg",
  "row_number", "rank", "dense_rank", "ntile", "lag", "lead",
  "first_value", "last_value", "nth_value", "cume_dist", "percent_rank",
  "json", "json_array", "json_array_length", "json_error_position", "json_extract",
  "json_group_array", "json_group_object", "json_insert", "json_object", "json_patch",
  "json_pretty", "json_quote", "json_remove", "json_replace", "json_set", "json_tree",
  "json_type", "json_valid", "jsonb", "jsonb_array", "jsonb_extract", "jsonb_insert",
  "jsonb_object", "jsonb_patch", "jsonb_remove", "jsonb_replace", "jsonb_set",
  "jsonb_group_array", "jsonb_group_object", "->", "->>",
  "timediff", "random", "sign", "likelihood", "likely", "unlikely", "soundex",
  "sqlite_source_id", "sqlite_compileoption_used", "sqlite_compileoption_get",
  "sqlite_offset", "concat", "concat_ws", "format", "printf", "unhex", "unicode",
  "load_extension",
]

type Reader = {buffer: Bytes, done: Bool}
type LineRead = {reader: Reader, line: Bytes?}
type OperationOutcome = {connections: List[Bytes], lines: List[Str]}

pure driver_limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

proc fatal(message: Str) {
  let _ = io.write_stderr(f"cli: {message}\n")
  let _ = io.flush_stderr()
  exit 1
}

pure hex_nibble(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { return byte - 48 }
  if byte >= 97 and byte <= 102 { return byte - 87 }
  -1
}

proc decode_hex(field: Bytes) -> Result[Bytes, Str] {
  if field.len() % 2 != 0 { return Err("odd hex length") }
  var output: List[Int] = []
  var index = 0
  while index < field.len() {
    let high = hex_nibble(field.byte_at(index) ?? -1)
    let low = hex_nibble(field.byte_at(index + 1) ?? -1)
    if high < 0 or low < 0 { return Err("invalid hex digit") }
    output += [high * 16 + low]
    index += 2
  }
  match bytes.from_ints(output) {
    Ok(data) => Ok(data),
    Err(_) => Err("invalid bytes")
  }
}

pure find_lf(data: Bytes) -> Int {
  var index = 0
  while index < data.len() {
    if (data.byte_at(index) ?? -1) == 10 { return index }
    index += 1
  }
  -1
}

proc next_line(reader: Reader) -> Result[LineRead, Str] {
  var current = reader
  loop {
    let lf = find_lf(current.buffer)
    if lf >= 0 {
      if lf > MAX_LINE_BYTES { return Err("input line too long") }
      let line = current.buffer[..lf]
      var rest = b""
      if lf + 1 < current.buffer.len() {
        rest = current.buffer.slice(offset: lf + 1)
      }
      return Ok(LineRead(reader: Reader(buffer: rest, done: current.done), line: line))
    }
    if current.buffer.len() > MAX_LINE_BYTES { return Err("input line too long") }
    if current.done {
      if current.buffer.len() > 0 { return Err("unterminated input line") }
      return Ok(LineRead(reader: current, line: null))
    }
    match io.stdin_read(READ_CHUNK) {
      Ok(chunk) => {
        if chunk.len() == 0 {
          current = Reader(buffer: current.buffer, done: true)
        } else {
          current = Reader(buffer: bytes.concat([current.buffer, chunk]), done: current.done)
        }
      },
      Err(error) => return Err("read error: " + error.message)
    }
  }
  Err("unreachable")
}

proc split_fields(line: Bytes) -> Result[List[Bytes], Str] {
  if line.len() == 0 { return Err("empty input line") }
  var fields: List[Bytes] = []
  var start = 0
  var index = 0
  while index <= line.len() {
    let at_end = index == line.len()
    if at_end or (line.byte_at(index) ?? -1) == 9 {
      if fields.len() >= MAX_FIELDS { return Err("too many fields") }
      fields += [line[start..index]]
      start = index + 1
    } else {
      let byte = line.byte_at(index) ?? -1
      if byte == 0 { return Err("NUL byte in input line") }
      if byte == 13 { return Err("carriage return in input line") }
    }
    index += 1
  }
  Ok(fields)
}

pure valid_connection_name(name: Bytes) -> Bool {
  if name.len() == 0 or name.len() > MAX_CONNECTION_NAME { return false }
  var index = 0
  while index < name.len() {
    let byte = name.byte_at(index) ?? 0
    if byte <= 32 or byte > 126 { return false }
    index += 1
  }
  true
}

pure list_has(items: List[Bytes], target: Bytes) -> Bool {
  for item in items {
    if item == target { return true }
  }
  false
}

pure has_zero_byte(data: Bytes) -> Bool {
  var index = 0
  while index < data.len() {
    if (data.byte_at(index) ?? -1) == 0 { return true }
    index += 1
  }
  false
}

proc error_text(error: failure.DbError) -> Str {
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
    failure.DbError.ResourceLimit {message, ..} => message
  }
}

proc error_line(error: failure.DbError) -> Str {
  let code = failure.result_code(error)
  let message = error_text(error)
  f"err\t{code.primary}\t{code.extended}\t{bytes.from_text(message).hex()}"
}

proc error_line_coded(primary: Int, extended: Int, message: Str) -> Str {
  f"err\t{primary}\t{extended}\t{bytes.from_text(message).hex()}"
}

pure unsupported(feature: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: feature, message: "unsupported: " + feature)
}

pure list_has_text(items: List[Str], target: Str) -> Bool {
  for item in items {
    if item == target { return true }
  }
  false
}

proc call_function(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[value.Value?, failure.DbError] {
  if (name == "min" or name == "max") and args.len() == 1 {
    return Err(unsupported("function " + name))
  }
  if list_has_text(UNIMPLEMENTED_FUNCTIONS, name) {
    return Err(unsupported("function " + name))
  }
  match scalar.call(name, args, facts) {
    Ok(found) => {
      if found != null { return Ok(found) }
    },
    Err(error) => return Err(error)
  }
  match date.call(name, args, facts) {
    Ok(found) => {
      if found != null { return Ok(found) }
    },
    Err(error) => return Err(error)
  }
  Ok(null)
}

proc run_query_unsupported(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Err(unsupported("subquery"))
}

pure output_column_name(item: ast.OutputExpr) -> Str {
  if item.alias != null {
    return item.alias ?? ""
  }
  match item.expr {
    ast.Column(reference) => if reference.schema == null and reference.table == null and reference.double_quoted {
      "\"" + reference.name.replace("\"", with: "\"\"") + "\""
    } else {
      item.source_text
    },
    else => item.source_text
  }
}

proc cell_text(item: value.Value) -> Result[Str, failure.DbError] {
  match item {
    value.SqlNull => Ok("n"),
    value.SqlInt(integer) => Ok(f"i{integer}"),
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) { return Ok("n") }
      match bytes.pack_float(real_value, "binary64", "big") {
        Ok(data) => Ok(f"f{data.hex()}"),
        Err(error) => Err(failure.DbError.Mismatch(message: "cannot encode real: " + error.message))
      }
    },
    value.SqlText(data) => Ok("t" + data.hex()),
    value.SqlBlob(data) => Ok("b" + data.hex())
  }
}

proc columns_line(names: List[Str]) -> Str {
  var parts: List[Str] = ["cols"]
  for name in names {
    parts += [bytes.from_text(name).hex()]
  }
  parts.join("\t")
}

proc row_line(cells: List[value.Value]) -> Result[Str, failure.DbError] {
  var parts: List[Str] = ["row"]
  for cell in cells {
    parts += [cell_text(cell)?]
  }
  Ok(parts.join("\t"))
}

proc evaluate_core(core: ast.SelectCore, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[List[Str], failure.DbError] {
  if core.source != null { return Err(unsupported("FROM")) }
  if core.group_by.len() > 0 { return Err(unsupported("GROUP BY")) }
  if core.having != null { return Err(unsupported("HAVING")) }
  if core.windows.len() > 0 { return Err(unsupported("WINDOW")) }
  var outputs: List[ast.OutputExpr] = []
  for column in core.columns {
    match column {
      ast.Output(item) => outputs += [item],
      ast.AllColumns => return Err(unsupported("wildcard column")),
      ast.TableColumns(_) => return Err(unsupported("wildcard column"))
    }
  }
  var names: List[Str] = []
  for item in outputs {
    names += [output_column_name(item)]
  }
  let environment = relation.Env(scopes: [], rows: [], parameters: parameters, facts: facts, limits: limits)
  var has_row = true
  if core.filter != null {
    let filter_expr = core.filter ?? ast.Literal(value.SqlNull)
    let filter_operand = rel_expr.evaluate(filter_expr, environment, call_function, run_query_unsupported)?
    if arithmetic.truth_of(filter_operand.value) != value.IsTrue {
      has_row = false
    }
  }
  var lines: List[Str] = [columns_line(names)]
  if has_row {
    var cells: List[value.Value] = []
    for item in outputs {
      let operand = rel_expr.evaluate(item.expr, environment, call_function, run_query_unsupported)?
      cells += [operand.value]
    }
    lines += [row_line(cells)?]
  }
  lines += ["done\t0\t0"]
  Ok(lines)
}

proc evaluate_select(select: ast.Select, parameters: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[List[Str], failure.DbError] {
  if select.with_clause != null { return Err(unsupported("WITH")) }
  if select.order_by.len() > 0 { return Err(unsupported("ORDER BY")) }
  if select.limit != null { return Err(unsupported("LIMIT")) }
  if select.offset != null { return Err(unsupported("OFFSET")) }
  match select.body {
    ast.Values(_) => Err(unsupported("VALUES")),
    ast.Compound(_, _, _) => Err(unsupported("compound SELECT")),
    ast.Core(core) => evaluate_core(core, parameters, facts, limits)
  }
}

proc execute_statement(parsed: ast.Parsed, bindings: List[value.Value], facts: relation.Facts, limits: transaction.Limits) -> Result[List[Str], failure.DbError] {
  match parsed.statement {
    ast.Query(select) => evaluate_select(select, bindings, facts, limits),
    ast.InsertRows(_) => Err(unsupported("INSERT")),
    ast.UpdateRows(_) => Err(unsupported("UPDATE")),
    ast.DeleteRows(_) => Err(unsupported("DELETE")),
    ast.MakeTable(_) => Err(unsupported("CREATE TABLE")),
    ast.MakeIndex(_) => Err(unsupported("CREATE INDEX")),
    ast.MakeView(_) => Err(unsupported("CREATE VIEW")),
    ast.MakeTrigger(_) => Err(unsupported("CREATE TRIGGER")),
    ast.MakeVirtual(_) => Err(unsupported("CREATE VIRTUAL TABLE")),
    ast.Drop(_) => Err(unsupported("DROP")),
    ast.Alter(_) => Err(unsupported("ALTER TABLE")),
    ast.Begin(_) => Err(unsupported("BEGIN")),
    ast.Commit => Err(unsupported("COMMIT")),
    ast.RollbackAll => Err(unsupported("ROLLBACK")),
    ast.RollbackTo(_) => Err(unsupported("ROLLBACK TO")),
    ast.Savepoint(_) => Err(unsupported("SAVEPOINT")),
    ast.Release(_) => Err(unsupported("RELEASE")),
    ast.RunPragma(_) => Err(unsupported("PRAGMA")),
    ast.RunVacuum(_) => Err(unsupported("VACUUM"))
  }
}

proc execute_sql(sql_bytes: Bytes, parameters: List[value.Value]) -> List[Str] {
  var sql_text = ""
  match sql_bytes.utf8() {
    Ok(text) => sql_text = text,
    Err(_) => return [error_line_coded(1, 1, "SQL text is not valid UTF-8")]
  }
  let limits = driver_limits()
  let facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: time.now())
  var lines: List[Str] = []
  var remaining = sql_text
  var first = true
  var saw_statement = false
  var aborted = false
  var going = true
  while going {
    match parser.parse_next(remaining, limits) {
      Ok(parsed_opt) => {
        if parsed_opt == null {
          going = false
        } else {
          let parsed = parsed_opt
          saw_statement = true
          let bindings: List[value.Value] = if first { parameters } else { [] }
          if first and parsed.parameter_names.len() != parameters.len() {
            fatal("binding count mismatch")
          }
          remaining = parsed.tail
          match execute_statement(parsed, bindings, facts, limits) {
            Ok(statement_lines) => lines += statement_lines,
            Err(error) => {
              lines += [error_line(error)]
              aborted = true
              going = false
            }
          }
          first = false
        }
      },
      Err(error) => {
        lines += [error_line(error)]
        aborted = true
        going = false
      }
    }
  }
  if !aborted and !saw_statement and parameters.len() > 0 {
    fatal("binding count mismatch")
  }
  lines
}

proc parse_protocol_int(data: Bytes) -> Result[Int, Str] {
  if data.len() == 0 { return Err("malformed value") }
  var start = 0
  if (data.byte_at(0) ?? 0) == 45 {
    start = 1
    if data.len() == 1 { return Err("malformed value") }
  }
  var index = start
  while index < data.len() {
    let byte = data.byte_at(index) ?? 0
    if byte < 48 or byte > 57 { return Err("malformed value") }
    index += 1
  }
  let decoded = data.utf8()
  if let Err(_) = decoded { return Err("malformed value") }
  let text = decoded ?? ""
  match text.parse_int() {
    Ok(integer) => Ok(integer),
    Err(_) => Err("malformed value")
  }
}

proc parse_protocol_value(field: Bytes) -> Result[value.Value, Str] {
  if field.len() == 0 { return Err("malformed value") }
  let tag = field.byte_at(0) ?? 0
  let rest = field[1..]
  if tag == 110 {
    if rest.len() == 0 { return Ok(value.SqlNull) }
    return Err("malformed value")
  }
  if tag == 105 {
    match parse_protocol_int(rest) {
      Ok(integer) => return Ok(value.SqlInt(integer)),
      Err(message) => return Err(message)
    }
  }
  if tag == 102 {
    if rest.len() != 16 { return Err("malformed value") }
    match decode_hex(rest) {
      Ok(bits) => match bytes.unpack_float(bits, offset: 0, format: "binary64", endian: "big") {
        Ok(real_value) => {
          if number.real_is_nan(real_value) { return Ok(value.SqlNull) }
          return Ok(value.SqlReal(real_value))
        },
        Err(_) => return Err("malformed value")
      },
      Err(_) => return Err("malformed value")
    }
  }
  if tag == 116 or tag == 98 {
    match decode_hex(rest) {
      Ok(data) => {
        if tag == 116 { return Ok(value.SqlText(data)) }
        return Ok(value.SqlBlob(data))
      },
      Err(_) => return Err("malformed value")
    }
  }
  Err("malformed value")
}

proc handle_open(connections: List[Bytes], name: Bytes, path_hex: Bytes, mode: Bytes) -> OperationOutcome {
  if !valid_connection_name(name) { fatal("invalid connection name") }
  if list_has(connections, name) { fatal("connection already open") }
  if connections.len() >= MAX_CONNECTIONS { fatal("too many connections") }
  if mode != b"ro" and mode != b"rw" and mode != b"rwc" { fatal("invalid open mode") }
  var path = b""
  match decode_hex(path_hex) {
    Ok(decoded) => path = decoded,
    Err(message) => fatal(message)
  }
  if path.len() == 0 { fatal("empty path") }
  if has_zero_byte(path) { fatal("NUL byte in path") }
  if path != b":memory:" {
    return OperationOutcome(connections: connections, lines: [error_line(unsupported("file database"))])
  }
  var next_connections = connections
  next_connections += [name]
  OperationOutcome(connections: next_connections, lines: [])
}

proc handle_close(connections: List[Bytes], name: Bytes) -> OperationOutcome {
  var found = false
  var kept: List[Bytes] = []
  for item in connections {
    if item == name {
      found = true
    } else {
      kept += [item]
    }
  }
  if !found { fatal("unknown connection") }
  OperationOutcome(connections: kept, lines: [])
}

proc handle_exec(connections: List[Bytes], name: Bytes, sql_hex: Bytes, value_fields: List[Bytes]) -> OperationOutcome {
  if !list_has(connections, name) { fatal("unknown connection") }
  if value_fields.len() > MAX_BINDINGS { fatal("too many values") }
  var sql_bytes = b""
  match decode_hex(sql_hex) {
    Ok(decoded) => sql_bytes = decoded,
    Err(message) => fatal(message)
  }
  var parameters: List[value.Value] = []
  for field in value_fields {
    match parse_protocol_value(field) {
      Ok(entry) => parameters += [entry],
      Err(message) => fatal(message)
    }
  }
  OperationOutcome(connections: connections, lines: execute_sql(sql_bytes, parameters))
}

proc main() {
  var connections: List[Bytes] = []
  var reader = Reader(buffer: b"", done: false)
  var running = true
  while running {
    var line_read = LineRead(reader: reader, line: null)
    match next_line(reader) {
      Ok(value) => line_read = value,
      Err(message) => fatal(message)
    }
    reader = line_read.reader
    let line_opt = line_read.line
    if line_opt == null {
      running = false
    } else {
      let line = line_opt
      var fields: List[Bytes] = []
      match split_fields(line) {
        Ok(value) => fields = value,
        Err(message) => fatal(message)
      }
      let op = fields[0]
      var outcome = OperationOutcome(connections: connections, lines: [])
      if op == b"open" {
        if fields.len() != 4 { fatal("open expects three fields") }
        outcome = handle_open(connections, fields[1], fields[2], fields[3])
      } else if op == b"close" {
        if fields.len() != 2 { fatal("close expects one field") }
        outcome = handle_close(connections, fields[1])
      } else if op == b"exec" {
        if fields.len() < 3 { fatal("exec expects connection and SQL") }
        outcome = handle_exec(connections, fields[1], fields[2], fields[3..])
      } else {
        fatal("unknown op")
      }
      connections = outcome.connections
      var lines = outcome.lines
      lines += ["end"]
      match io.write_stdout(lines.join("\n") + "\n") {
        Ok(_) => (),
        Err(error) => fatal("output error: " + error.message)
      }
      match io.flush_stdout() {
        Ok(_) => (),
        Err(error) => fatal("output error: " + error.message)
      }
    }
  }
  exit 0
}
