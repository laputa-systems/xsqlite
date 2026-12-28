use bytes
use io
use src.api.engine as engine
use src.api.file as file
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.rel.value.number
use src.sql.parser

const MAX_LINE_BYTES = 1048576
const MAX_CONNECTIONS = 32
const MAX_CONNECTION_NAME = 64
const MAX_FIELDS = 4096
const MAX_BINDINGS = 2048
const READ_CHUNK = 65536

type Reader = {buffer: Bytes, done: Bool}
type LineRead = {reader: Reader, line: Bytes?}
enum DriverConnection { Memory(conn.Connection), Disk(file.Database) }
type OpenConnection = {name: Bytes, handle: DriverConnection}
type OperationOutcome = {connections: List[OpenConnection], lines: List[Str]}
type HandleOutcome = {handle: DriverConnection, lines: List[Str], failed: Bool}
type StepLines = {lines: List[Str], failed: Bool}

## Resource bounds for every driver connection: the pinned corpus has 10000-row tables with several secondary indexes (a few thousand dirty pages in an in-memory snapshot) and sorts/groupings of 10000 rows.
pure driver_limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 100000, sort_rows: 1000000)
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

pure has_connection(connections: List[OpenConnection], name: Bytes) -> Bool {
  for item in connections {
    if item.name == name { return true }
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
    failure.DbError.Unsupported {feature, message} => if feature == "load_extension" { message } else { "unsupported: " + feature },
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

proc encode_rows(columns: List[Str], rows: List[List[value.Value]], connection: conn.Connection) -> StepLines {
  var lines: List[Str] = [columns_line(columns)]
  var encode_error = ""
  for row in rows {
    match row_line(row) {
      Ok(text) => lines += [text],
      Err(error) => {
        encode_error = error_line(error)
        break
      }
    }
  }
  if encode_error != "" {
    lines += [encode_error]
    StepLines(lines: lines, failed: true)
  } else {
    lines += [f"done\t{connection.changes}\t{connection.last_rowid}"]
    StepLines(lines: lines, failed: false)
  }
}

proc execution_lines(execution: conn.Execution) -> StepLines {
  if execution.cursor.columns.len() == 0 {
    return encode_rows(execution.cursor.columns, [], execution.connection)
  }
  var rows: List[List[value.Value]] = []
  let attempt = try {
    for row in execution.cursor.rows {
      rows += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => encode_rows(execution.cursor.columns, rows, execution.connection),
    Err(error) => {
      var lines: List[Str] = [columns_line(execution.cursor.columns)]
      for row in rows {
        match row_line(row) {
          Ok(text) => lines += [text],
          Err(_) => { break }
        }
      }
      lines += [error_line(to_db_error(error))]
      StepLines(lines: lines, failed: true)
    }
  }
}

proc run_memory(connection: conn.Connection, parsed: ast.Parsed, bindings: List[value.Value]) -> HandleOutcome {
  match engine.step(connection, parsed, bindings) {
    Err(failed) => match failed {
      engine.StatementFailure.Failed {connection: next, cause: cause} => HandleOutcome(handle: Memory(next), lines: [columns_line([]), error_line(cause)], failed: true)
    },
    Ok(execution) => {
      let encoded = execution_lines(execution)
      HandleOutcome(handle: Memory(execution.connection), lines: encoded.lines, failed: encoded.failed)
    }
  }
}

proc run_disk(database: file.Database, parsed: ast.Parsed, bindings: List[value.Value]) -> HandleOutcome {
  let call = file.step(database, parsed, bindings)
  match call.result {
    Err(error) => HandleOutcome(handle: Disk(call.database), lines: [columns_line([]), error_line(error)], failed: true),
    Ok(ready) => {
      let encoded = encode_rows(ready.columns, ready.rows, ready.connection)
      HandleOutcome(handle: Disk(call.database), lines: encoded.lines, failed: encoded.failed)
    }
  }
}

proc run_parsed(handle: DriverConnection, parsed: ast.Parsed, bindings: List[value.Value]) -> HandleOutcome {
  match handle {
    Memory(connection) => run_memory(connection, parsed, bindings),
    Disk(database) => run_disk(database, parsed, bindings)
  }
}

proc execute_sql(handle: DriverConnection, sql_bytes: Bytes, parameters: List[value.Value]) -> HandleOutcome {
  var sql_text = ""
  match sql_bytes.utf8() {
    Ok(text) => sql_text = text,
    Err(_) => return HandleOutcome(handle: handle, lines: [error_line_coded(1, 1, "SQL text is not valid UTF-8")], failed: true)
  }
  var limits = driver_limits()
  match handle {
    Memory(connection) => { limits = connection.limits },
    Disk(database) => { limits = database.connection.limits }
  }
  var current = handle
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
          let outcome = run_parsed(current, parsed, bindings)
          lines += outcome.lines
          current = outcome.handle
          if outcome.failed {
            aborted = true
            going = false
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
  HandleOutcome(handle: current, lines: lines, failed: aborted)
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

proc handle_open(connections: List[OpenConnection], name: Bytes, path_hex: Bytes, mode: Bytes, profile: conn.DurabilityProfile, has_profile: Bool) -> OperationOutcome {
  if !valid_connection_name(name) { fatal("invalid connection name") }
  if has_connection(connections, name) { fatal("connection already open") }
  if connections.len() >= MAX_CONNECTIONS { fatal("too many connections") }
  if mode != b"ro" and mode != b"rw" and mode != b"rwc" { fatal("invalid open mode") }
  var receipt_lines: List[Str] = []
  if has_profile { receipt_lines += [f"receipt\tdurability={conn.durability_text(profile)}"] }
  var path = b""
  match decode_hex(path_hex) {
    Ok(decoded) => path = decoded,
    Err(message) => fatal(message)
  }
  if path.len() == 0 { fatal("empty path") }
  if has_zero_byte(path) { fatal("NUL byte in path") }
  let open_mode: conn.OpenMode = if mode == b"ro" {
    conn.OpenReadOnly
  } else if mode == b"rw" {
    conn.OpenReadWrite
  } else {
    conn.OpenCreate
  }
  if path == b":memory:" {
    match engine.open_memory(open_mode, driver_limits(), profile) {
      Ok(connection) => {
        var next_connections = connections
        next_connections += [OpenConnection(name: name, handle: Memory(connection))]
        OperationOutcome(connections: next_connections, lines: receipt_lines)
      },
      Err(error) => OperationOutcome(connections: connections, lines: [error_line(error)])
    }
  } else {
    let path_text = match path.utf8() {
      Ok(text) => text,
      Err(_) => { return OperationOutcome(connections: connections, lines: [error_line(failure.DbError.CantOpen(message: "unable to open database file"))]) }
    }
    match file.open(Path(path_text), open_mode, driver_limits(), profile) {
      Ok(database) => {
        var next_connections = connections
        next_connections += [OpenConnection(name: name, handle: Disk(database))]
        OperationOutcome(connections: next_connections, lines: receipt_lines)
      },
      Err(error) => OperationOutcome(connections: connections, lines: [error_line(error)])
    }
  }
}

proc handle_close(connections: List[OpenConnection], name: Bytes) -> OperationOutcome {
  var found = false
  var kept: List[OpenConnection] = []
  var lines: List[Str] = []
  for item in connections {
    if item.name == name {
      found = true
      match item.handle {
        Memory(_) => {},
        Disk(database) => match file.close(database) {
          Ok(_) => {},
          Err(error) => { lines += [error_line(error)] }
        }
      }
    } else {
      kept += [item]
    }
  }
  if !found { fatal("unknown connection") }
  OperationOutcome(connections: kept, lines: lines)
}

proc handle_exec(connections: List[OpenConnection], name: Bytes, sql_hex: Bytes, value_fields: List[Bytes]) -> OperationOutcome {
  var position = -1
  var i = 0
  while i < connections.len() {
    if connections[i].name == name { position = i }
    i += 1
  }
  if position < 0 { fatal("unknown connection") }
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
  let target = connections[position]
  let outcome = execute_sql(target.handle, sql_bytes, parameters)
  var updated: List[OpenConnection] = []
  var j = 0
  while j < connections.len() {
    if j == position {
      updated += [OpenConnection(name: target.name, handle: outcome.handle)]
    } else {
      updated += [connections[j]]
    }
    j += 1
  }
  OperationOutcome(connections: updated, lines: outcome.lines)
}

proc main() {
  var connections: List[OpenConnection] = []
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
        if fields.len() != 4 and fields.len() != 5 { fatal("open expects three or four fields") }
        var profile = conn.Durable
        var has_profile = false
        if fields.len() == 5 {
          has_profile = true
          if fields[4] == b"unsafe" {
            profile = conn.UnsafeNonDurable
          } else if fields[4] == b"durable" {
            profile = conn.Durable
          } else {
            fatal("invalid open profile")
          }
        }
        outcome = handle_open(connections, fields[1], fields[2], fields[3], profile, has_profile)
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
