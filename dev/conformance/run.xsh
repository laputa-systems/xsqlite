##! Conformance runner for the pinned sqllogictest corpus.
##! Drivers: `oracle` speaks the pinned SQLite adapter protocol; `native`
##! starts the pinned xsh on src/cli/main.xsh with the same protocol.
##! Reports are TSV with the exact engine and corpus revisions, one row per
##! inventory row. Outcomes are unsupported, divergent, crashed, timeout,
##! pass and not-run. A not-run row is never a pass. Time and output are
##! bounded per file, and a per-file canary rejects a driver that prints
##! canned output.

use sqllogictest

const DEFAULT_REVISION = "c93ac416f05635ff5cc490009add936d9753d01d"
const DEFAULT_FILE_TIMEOUT_MS = 120000
const DEFAULT_OUTPUT_LIMIT = 67108864
const DEFAULT_ENGINE_NAME = "sqlite"
const CANARY_DB_HEX = "3a6d656d6f72793a"

error RunError =
  Timeout(message: Str) |
  Crashed(message: Str)

type InvRow = {
  id: Str,
  source_revision: Str,
  path: Str,
  sha256: Str,
  statements: Int,
  queries: Int,
  unit: Str,
  capability: Str,
  disposition: Str,
  reason: Str
}

type ReportRow = {
  id: Str,
  path: Str,
  disposition: Str,
  unit: Str,
  capability: Str,
  outcome: Str,
  executed: Int,
  skipped: Int,
  passed: Int,
  unsupported: Int,
  divergent: Int,
  limited: Int,
  detail: Str
}

type Eval = {
  outcome: Str,
  executed: Int,
  skipped: Int,
  passed: Int,
  unsupported: Int,
  divergent: Int,
  limited: Int,
  detail: Str
}

type ExpectedError = {id: Str, line: Int, message: Str}
type DriverConfig = {kind: Str, target: Path, argv: List[Str]}
type ProtoRead = {line: Str?, total: Int}
type SimpleEnd = {errored: Bool, message: Str, total: Int}
type ExecResult = {errored: Bool, message: Str, extended: Int, column_counts: List[Int], rows: List[List[Str]], total: Int}
type RenderedRow = {key: Str, cells: List[Str]}
type Canary = {a: Int, b: Int, expected: Int}

pure hex_digit(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { return byte - 48 }
  if byte >= 97 and byte <= 102 { return byte - 87 }
  -1
}

pure valid_hex(text: Str) -> Bool {
  if text.byte_len() % 2 != 0 { return false }
  for index in range(text.byte_len()) {
    let byte = text.byte_at(index) ?? -1
    if hex_digit(byte) < 0 { return false }
  }
  true
}

pure decimal_cell(text: Str) -> Bool {
  if text.byte_len() == 0 { return false }
  var start = 0
  if text.byte_at(0) == 45 {
    start = 1
    if text.byte_len() == 1 { return false }
  }
  for index in range(start, text.byte_len()) {
    let byte = text.byte_at(index) ?? -1
    if byte < 48 or byte > 57 { return false }
  }
  text.parse_int() is Ok(_)
}

pure valid_hex_at(text: Str, start: Int) -> Bool {
  let length = text.byte_len() - start
  if length % 2 != 0 { return false }
  var index = start
  let end = text.byte_len()
  while index < end {
    let byte = text.byte_at(index) ?? -1
    if hex_digit(byte) < 0 { return false }
    index += 1
  }
  true
}

pure decimal_at(text: Str, start: Int) -> Bool {
  let end = text.byte_len()
  if start >= end { return false }
  var pos = start
  var negative = false
  if text.byte_at(pos) == 45 {
    negative = true
    pos += 1
    if pos >= end { return false }
  }
  let limit = 922337203685477580
  var acc = 0
  while pos < end {
    let byte = text.byte_at(pos) ?? -1
    if byte < 48 or byte > 57 { return false }
    let digit = byte - 48
    if acc > limit { return false }
    if acc == limit {
      if negative {
        if digit > 8 { return false }
      } else {
        if digit > 7 { return false }
      }
    }
    acc = acc * 10 + digit
    pos += 1
  }
  pos > start and !(negative and pos == start + 1)
}

pure validate_cell(cell: Str) -> Bool {
  if cell == "n" { return true }
  let length = cell.byte_len()
  if length == 0 { return false }
  let prefix = cell.byte_at(0) ?? 0
  if prefix == 105 {
    decimal_at(cell, 1)
  } else if prefix == 102 {
    length == 17 and valid_hex_at(cell, 1)
  } else if prefix == 116 or prefix == 98 {
    valid_hex_at(cell, 1)
  } else {
    false
  }
}

pure render_hex_text(hex: Str) -> Str? {
  if !valid_hex(hex) { return null }
  if hex.byte_len() == 0 { return "(empty)" }
  var values: List[Int] = []
  for pair in range(hex.byte_len() / 2) {
    let high = hex_digit(hex.byte_at(pair * 2) ?? -1)
    let low = hex_digit(hex.byte_at(pair * 2 + 1) ?? -1)
    let byte = high * 16 + low
    if byte >= 32 and byte <= 126 {
      values += [byte]
    } else {
      values += [64]
    }
  }
  let data = bytes.from_ints(values) ?? b""
  data.utf8() ?? "@"
}

pure decode_real(hex: Str) -> Float? {
  if hex.byte_len() != 16 or !valid_hex(hex) { return null }
  var bytes_list: List[Int] = []
  for pair in range(8) {
    let high = hex_digit(hex.byte_at(pair * 2) ?? -1)
    let low = hex_digit(hex.byte_at(pair * 2 + 1) ?? -1)
    bytes_list += [high * 16 + low]
  }
  let packed_result = bytes.from_ints(bytes_list)
  if let Err(_) = packed_result { return null }
  if let Ok(packed) = packed_result {
    let value_result = bytes.unpack_float(packed, offset: 0, format: "binary64", endian: "big")
    if let Err(_) = value_result { return null }
    if let Ok(value) = value_result { return value }
  }
  null
}

pure render_large_real(value: Float) -> Str? {
  let formatted = value.format_number(conversion: "e", precision: 15)
  if let Err(_) = formatted { return null }
  var text = ""
  if let Ok(value_text) = formatted { text = value_text }
  var sign = ""
  if text.starts_with("-") {
    sign = "-"
    text = text.byte_slice(1)
  }
  let parts = text.split(separator: "e")
  if parts.len() != 2 { return null }
  let exponent = parts[1].parse_int() ?? 0
  let digits = parts[0].replace(".", with: "")
  if exponent + 1 >= digits.byte_len() {
    var expanded = digits
    for _ in range(exponent + 1 - digits.byte_len()) {
      expanded += "0"
    }
    return f"{sign}{expanded}.000"
  }
  let cut = exponent + 1
  if cut <= 0 { return null }
  let whole = digits.byte_slice(0, cut)
  f"{sign}{whole}.000"
}

pure render_real_value(value: Float) -> Str? {
  if value.abs() >= 1000000000000000.0 {
    return render_large_real(value)
  }
  let formatted = value.format_number(conversion: "f", precision: 3)
  if let Ok(text) = formatted { return text }
  null
}

pure render_real(hex: Str) -> Str? {
  let value = decode_real(hex)
  if value == null { return null }
  render_real_value(value ?? 0.0)
}

pure render_int_from_real(hex: Str) -> Str? {
  let value = decode_real(hex)
  if value == null { return null }
  let real = value ?? 0.0
  let truncated = if real >= 0.0 { real.floor() } else { real.ceil() }
  if let Ok(number) = truncated { return f"{number}" }
  null
}

pure render_real_as_text(hex: Str) -> Str? {
  let value = decode_real(hex)
  if value == null { return null }
  let real = value ?? 0.0
  let formatted = real.format_number(conversion: "g", precision: 15)
  if let Err(_) = formatted { return null }
  if let Ok(text) = formatted {
    if text.find(".") == null and text.find("e") == null and text.find("E") == null {
      return text + ".0"
    }
    return text
  }
  null
}

pure integer_prefix(text: Str) -> Str {
  let length = text.byte_len()
  var index = 0
  while index < length {
    let byte = text.byte_at(index) ?? 0
    if byte == 32 or byte == 9 or byte == 10 or byte == 13 { index += 1 } else { break }
  }
  var sign = ""
  if index < length {
    let byte = text.byte_at(index) ?? 0
    if byte == 45 { sign = "-"; index += 1 } else if byte == 43 { index += 1 }
  }
  let start = index
  while index < length {
    let byte = text.byte_at(index) ?? 0
    if byte >= 48 and byte <= 57 { index += 1 } else { break }
  }
  if index == start { return "0" }
  sign + text.byte_slice(start, index - start)
}

pure float_prefix(text: Str) -> Str {
  let length = text.byte_len()
  var index = 0
  while index < length {
    let byte = text.byte_at(index) ?? 0
    if byte == 32 or byte == 9 or byte == 10 or byte == 13 { index += 1 } else { break }
  }
  let start = index
  if index < length {
    let byte = text.byte_at(index) ?? 0
    if byte == 45 or byte == 43 { index += 1 }
  }
  var digits = 0
  while index < length {
    let byte = text.byte_at(index) ?? 0
    if byte >= 48 and byte <= 57 { index += 1; digits += 1 } else { break }
  }
  if index < length and text.byte_at(index) == 46 {
    let dot = index
    index += 1
    while index < length {
      let byte = text.byte_at(index) ?? 0
      if byte >= 48 and byte <= 57 { index += 1; digits += 1 } else { break }
    }
    if digits == 0 and index == dot + 1 { index = dot }
  }
  if digits == 0 { return "0" }
  if index < length {
    let byte = text.byte_at(index) ?? 0
    if byte == 101 or byte == 69 {
      let exp_start = index
      index += 1
      if index < length {
        let sign = text.byte_at(index) ?? 0
        if sign == 45 or sign == 43 { index += 1 }
      }
      let exp_digits = index
      while index < length {
        let byte = text.byte_at(index) ?? 0
        if byte >= 48 and byte <= 57 { index += 1 } else { break }
      }
      if index == exp_digits { index = exp_start }
    }
  }
  text.byte_slice(start, index - start)
}

pure render_cell(cell: Str, type_char: Int) -> Str? {
  if cell == "n" { return "NULL" }
  let prefix = cell.byte_at(0) ?? 0
  let rest = cell.byte_slice(1)
  if type_char == 84 {
    if prefix == 116 { return render_hex_text(rest) }
    if prefix == 105 { return rest }
    if prefix == 102 { return render_real_as_text(rest) }
    return null
  }
  if type_char == 73 {
    if prefix == 105 { return rest }
    if prefix == 102 { return render_int_from_real(rest) }
    if prefix == 116 {
      let text = render_hex_text(rest)
      if text == null { return null }
      return integer_prefix(text ?? "")
    }
    return null
  }
  if type_char == 82 {
    if prefix == 102 { return render_real(rest) }
    if prefix == 105 {
      let number = rest.parse_int() ?? 0
      return render_real_value(number.float())
    }
    if prefix == 116 {
      let text = render_hex_text(rest)
      if text == null { return null }
      let parsed = float_prefix(text ?? "").parse_float() ?? 0.0
      return render_real_value(parsed)
    }
    return null
  }
  null
}

pure flatten_cells(rows: List[RenderedRow]) -> List[Str] {
  var values: List[Str] = []
  for row in rows {
    values += row.cells
  }
  values
}

pure render_values(types: Str, rows: List[List[Str]], sort_mode: Str) -> Result[List[Str], Str] {
  let width = types.byte_len()
  if sort_mode == "rowsort" and width > 1 {
    var rendered_rows: List[RenderedRow] = []
    var row_number = 0
    for row in rows {
      if row.len() != width {
        return Err(f"row {row_number} has {row.len()} cells, type string wants {width}")
      }
      var cells: List[Str] = []
      var column = 0
      for cell in row {
        let rendered = render_cell(cell, types.byte_at(column) ?? 0)
        if rendered == null {
          return Err(f"type mismatch at row {row_number} column {column}: expected {types.byte_slice(column, 1)}, got {cell}")
        }
        cells += [rendered ?? ""]
        column += 1
      }
      let key = cells.join("\t")
      rendered_rows += [RenderedRow(key: key, cells: cells)]
      row_number += 1
    }
    let ordered = rendered_rows |> sort-by .key
    return Ok(flatten_cells(ordered))
  }
  var values: List[Str] = []
  var row_number = 0
  let single_type = if width == 1 { types.byte_at(0) ?? 0 } else { -1 }
  for row in rows {
    if row.len() != width {
      return Err(f"row {row_number} has {row.len()} cells, type string wants {width}")
    }
    var column = 0
    for cell in row {
      let type_code = if single_type >= 0 { single_type } else { types.byte_at(column) ?? 0 }
      if type_code == 73 and cell.byte_len() > 0 and (cell.byte_at(0) ?? 0) == 105 {
        values += [cell.byte_slice(1)]
      } else {
        let rendered = render_cell(cell, type_code)
        if rendered == null {
          return Err(f"type mismatch at row {row_number} column {column}: expected {types.byte_slice(column, 1)}, got {cell}")
        }
        values += [rendered ?? ""]
      }
      column += 1
    }
    row_number += 1
  }
  if sort_mode == "valuesort" or sort_mode == "rowsort" {
    let ordered = values |> sort()
    return Ok(ordered)
  }
  Ok(values)
}

pure md5_values(values: List[Str]) -> Str {
  var text = ""
  if values.len() > 0 {
    text = values.join("\n") + "\n"
  }
  bytes.from_text(text).md5().hex()
}

pure detail_with(details: List[Str], message: Str) -> Str {
  if details.len() == 0 { return message }
  let sep = " | "
  clip(f"{message}; {details.join(sep)}", 8000)
}

pure clip(text: Str, limit: Int) -> Str {
  if text.byte_len() <= limit { return text }
  text.byte_slice(0, limit) + "..."
}

pure error_outcome(error: RunError) -> Str {
  match error {
    RunError.Timeout {..} => "timeout"
    RunError.Crashed {..} => "crashed"
  }
}

pure error_message(error: RunError) -> Str {
  match error {
    RunError.Timeout {message} => message
    RunError.Crashed {message} => message
  }
}

proc map_process(error: ProcessError) -> RunError {
  if error is ProcessError.Timeout {
    RunError.Timeout(message: error.message)
  } else {
    RunError.Crashed(message: error.message)
  }
}

pure make_eval(outcome: Str, executed: Int, skipped: Int, passed: Int, unsupported: Int, divergent: Int, detail: Str) -> Eval {
  Eval(outcome: outcome, executed: executed, skipped: skipped, passed: passed,
       unsupported: unsupported, divergent: divergent, limited: 0, detail: detail)
}

pure canary_for(row: InvRow) -> Canary {
  let first = hex_digit(row.sha256.byte_at(0) ?? 48)
  let second = hex_digit(row.sha256.byte_at(1) ?? 48)
  let third = hex_digit(row.sha256.byte_at(2) ?? 48)
  let fourth = hex_digit(row.sha256.byte_at(3) ?? 48)
  let a = ((first * 16 + second) % 40) + 1
  let b = ((third * 16 + fourth) % 40) + 1
  Canary(a: a, b: b, expected: a + b)
}

proc proto_send(handle: ProcessHandle, line: Str) -> Result[Unit, RunError] {
  let data = bytes.from_text(line + "\n")
  var offset = 0
  while offset < data.len() {
    let remaining = data.len() - offset
    let length = if remaining > 65536 { 65536 } else { remaining }
    let chunk = data.slice(offset: offset, length: length)
    let written = handle.write_stdin(chunk)
    if let Err(error) = written {
      return Err(map_process(error))
    }
    var count = 0
    if let Ok(value) = written { count = value }
    if count <= 0 {
      return Err(RunError.Crashed(message: "driver stdin accepted no bytes"))
    }
    offset += count
  }
  Ok(())
}

proc proto_read(handle: ProcessHandle, total: Int, limit: Int) -> Result[ProtoRead, RunError] {
  let read = handle.read_stdout_line(max_bytes: sqllogictest.MAX_LINE_BYTES)
  if let Err(error) = read {
    return Err(map_process(error))
  }
  var maybe: Bytes? = null
  if let Ok(value) = read { maybe = value }
  if maybe == null {
    return Ok(ProtoRead(line: null, total: total))
  }
  let raw = maybe ?? b""
  let next_total = total + raw.len()
  if next_total > limit {
    return Err(RunError.Crashed(message: f"driver output exceeded {limit} bytes"))
  }
  let decoded = raw.utf8()
  if let Err(error) = decoded {
    return Err(RunError.Crashed(message: f"driver output is not UTF-8: {error.message}"))
  }
  var line = ""
  if let Ok(value) = decoded { line = value }
  Ok(ProtoRead(line: line, total: next_total))
}

proc read_simple_end(handle: ProcessHandle, start_total: Int, limit: Int) -> Result[SimpleEnd, RunError] {
  var total = start_total
  var errored = false
  var message = ""
  loop {
    let read = proto_read(handle, total, limit)
    if let Err(error) = read { return Err(error) }
    var value = ProtoRead(line: null, total: total)
    if let Ok(found) = read { value = found }
    total = value.total
    let maybe = value.line
    if maybe == null {
      return Err(RunError.Crashed(message: "driver closed output before end"))
    }
    let line = maybe ?? ""
    if line == "end" {
      return Ok(SimpleEnd(errored: errored, message: message, total: total))
    }
    let fields = line.split(separator: "\t")
    if fields.len() == 4 and fields[0] == "err" {
      let primary = fields[1].parse_int()
      let extended = fields[2].parse_int()
      let decoded = render_hex_text(fields[3])
      if primary is Ok(_) and extended is Ok(_) and decoded != null {
        errored = true
        message = decoded ?? ""
        continue
      }
    }
    return Err(RunError.Crashed(message: f"malformed driver line while waiting for end: {clip(line, 120)}"))
  }
  Err(RunError.Crashed(message: "unreachable"))
}

proc read_exec_response(handle: ProcessHandle, start_total: Int, limit: Int) -> Result[ExecResult, RunError] {
  var total = start_total
  var errored = false
  var message = ""
  var extended_code = 0
  var column_counts: List[Int] = []
  var rows: List[List[Str]] = []
  var in_block = false
  var current_cols = 0
  loop {
    let read = proto_read(handle, total, limit)
    if let Err(error) = read { return Err(error) }
    var value = ProtoRead(line: null, total: total)
    if let Ok(found) = read { value = found }
    total = value.total
    let maybe = value.line
    if maybe == null {
      return Err(RunError.Crashed(message: "driver closed output before end"))
    }
    let line = maybe ?? ""
    if line == "end" {
      if in_block {
        return Err(RunError.Crashed(message: "driver ended result block without done"))
      }
      return Ok(ExecResult(errored: errored, message: message, extended: extended_code,
                           column_counts: column_counts, rows: rows, total: total))
    }
    let fields = line.split(separator: "\t")
    if fields.len() == 0 {
      return Err(RunError.Crashed(message: "empty driver line before end"))
    }
    let tag = fields[0]
    if tag == "cols" {
      if errored or in_block {
        return Err(RunError.Crashed(message: "driver columns out of order"))
      }
      for index in range(1, fields.len()) {
        if !valid_hex(fields[index]) {
          return Err(RunError.Crashed(message: "driver column name is not lowercase hex"))
        }
      }
      current_cols = fields.len() - 1
      column_counts += [current_cols]
      in_block = true
    } else if tag == "row" {
      if !in_block or errored {
        return Err(RunError.Crashed(message: "driver row outside result block"))
      }
      let cells = fields[1..]
      if cells.len() != current_cols {
        return Err(RunError.Crashed(message: f"driver row has {cells.len()} cells, columns say {current_cols}"))
      }
      for cell in cells {
        if !validate_cell(cell) {
          return Err(RunError.Crashed(message: f"malformed driver cell: {clip(cell, 40)}"))
        }
      }
      rows += [cells]
    } else if tag == "done" {
      if !in_block or errored or fields.len() != 3 {
        return Err(RunError.Crashed(message: "malformed driver done line"))
      }
      let changes = fields[1].parse_int()
      let last_rowid = fields[2].parse_int()
      if changes is Err(_) or last_rowid is Err(_) {
        return Err(RunError.Crashed(message: "driver done line has non-integer fields"))
      }
      in_block = false
    } else if tag == "err" {
      if fields.len() != 4 {
        return Err(RunError.Crashed(message: "malformed driver err line"))
      }
      let primary = fields[1].parse_int()
      let extended = fields[2].parse_int()
      let decoded = render_hex_text(fields[3])
      if primary is Err(_) or extended is Err(_) or decoded == null {
        return Err(RunError.Crashed(message: "driver err line is malformed"))
      }
      errored = true
      message = decoded ?? ""
      if let Ok(number) = extended { extended_code = number }
      in_block = false
    } else {
      return Err(RunError.Crashed(message: f"unknown driver line: {clip(line, 120)}"))
    }
  }
  Err(RunError.Crashed(message: "unreachable"))
}

proc check_canary(handle: ProcessHandle, row: InvRow, start_total: Int, limit: Int) -> Result[Int, RunError] {
  let probe = canary_for(row)
  proto_send(handle, f"open\tcanary\t{CANARY_DB_HEX}\trwc")?
  let opened = read_simple_end(handle, start_total, limit)?
  if opened.errored {
    return Err(RunError.Crashed(message: f"canary open failed: {opened.message}"))
  }
  let sql = f"SELECT {probe.a} + {probe.b}"
  proto_send(handle, f"exec\tcanary\t{bytes.from_text(sql).hex()}")?
  let response = read_exec_response(handle, opened.total, limit)?
  if response.errored {
    return Err(RunError.Crashed(message: f"canary exec failed: {response.message}"))
  }
  if response.column_counts.len() != 1 or response.column_counts[0] != 1 or response.rows.len() != 1 {
    return Err(RunError.Crashed(message: "canary exec returned the wrong result shape"))
  }
  if response.rows[0].len() != 1 or response.rows[0][0] != f"i{probe.expected}" {
    return Err(RunError.Crashed(message: "canary exec returned the wrong value"))
  }
  proto_send(handle, "close\tcanary")?
  let closed = read_simple_end(handle, response.total, limit)?
  if closed.errored {
    return Err(RunError.Crashed(message: f"canary close failed: {closed.message}"))
  }
  Ok(closed.total)
}

proc abort_process(handle: ProcessHandle) {
  let cancelled = handle.cancel(signal: "TERM", kill_after: 100ms)
  if cancelled is Err(_) { () }
}

proc reset_db(path: Path) {
  let removals: List[Path] = [path, fp"{path.display()}-journal", fp"{path.display()}-wal", fp"{path.display()}-shm"]
  for item in removals {
    let removed = item.remove()
    if removed is Err(_) { () }
  }
}

pure first_diff(expected: List[Str], actual: List[Str]) -> Str {
  if expected.len() != actual.len() {
    return f"expected {expected.len()} values, got {actual.len()}"
  }
  for index in range(expected.len()) {
    if expected[index] != actual[index] {
      return f"at value {index} expected [{clip(expected[index], 80)}] got [{clip(actual[index], 80)}]"
    }
  }
  "values match"
}

pure contains_unsupported(message: Str) -> Bool {
  message.lower().find("unsupported") != null
}

pure expected_error(errors: List[ExpectedError], id: Str, line: Int) -> Str? {
  for item in errors {
    if item.id == id and item.line == line { return item.message }
  }
  null
}

proc read_expected_errors(path: Path) -> Result[List[ExpectedError], Str] {
  let opened = path.read_text()
  if let Err(error) = opened {
    return Err(f"cannot read {path.display()}: {error.message}")
  }
  var items: List[ExpectedError] = []
  for line in (opened ?? "").split("\n") {
    if line == "" or line.starts_with("#") { continue }
    let fields = line.split(separator: "\t")
    let number = if fields.len() == 4 { fields[1].parse_int() ?? -1 } else { -1 }
    if number <= 0 or fields[2] == "" or fields[3] == "" {
      return Err(f"{path.display()}: expected id, line, message and reason: {line}")
    }
    items += [ExpectedError(id: fields[0], line: number, message: fields[2])]
  }
  Ok(items)
}

proc run_with_handle(handle: ProcessHandle, row: InvRow, records: List[sqllogictest.SlqRecord], errors: List[ExpectedError], engine: Str,
                     db_path: Path, timeout_ms: Int, output_limit: Int, record_start: Int, record_end: Int, prefix_statements: Bool) -> Eval {
  var executed = 0
  var skipped = 0
  var passed = 0
  var unsupported = 0
  var divergent = 0
  var limited = 0
  var details: List[Str] = []
  var total = 0
  var threshold = 8
  var label_hashes: Map[Str] = {}
  let start_result = time.monotonic()
  var started = 0
  if let Ok(value) = start_result { started = value }

  let canary_result = check_canary(handle, row, total, output_limit)
  if let Err(error) = canary_result {
    abort_process(handle)
    return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, error_message(error))
  }
  var canary_total = 0
  if let Ok(value) = canary_result { canary_total = value }
  total = canary_total

  let sent_open = proto_send(handle, f"open\tmain\t{db_path.bytes().hex()}\trwc")
  if let Err(error) = sent_open {
    abort_process(handle)
    return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, error_message(error))
  }
  let open_result = read_simple_end(handle, total, output_limit)
  if let Err(error) = open_result {
    abort_process(handle)
    return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, error_message(error))
  }
  var opened = SimpleEnd(errored: false, message: "", total: total)
  if let Ok(value) = open_result { opened = value }
  total = opened.total
  if opened.errored {
    abort_process(handle)
    return make_eval("crashed", executed, skipped, passed, unsupported, divergent, f"open main failed: {opened.message}")
  }

  var applicable = 0
  for record in records {
    if sqllogictest.is_skipped(record.conditions, engine) {
      if applicable >= record_start {
        if record_end < 0 {
          skipped += 1
        } else if applicable < record_end {
          skipped += 1
        }
      }
      continue
    }
    if record.kind == "hash-threshold" {
      threshold = record.threshold
      continue
    }
    if record.kind == "halt" {
      break
    }
    if applicable < record_start {
      var replaying = prefix_statements
      if record.kind != "statement" { replaying = false }
      if replaying {
        let prefix_hex = bytes.from_text(record.sql).hex()
        let prefix_sent = proto_send(handle, f"exec\tmain\t{prefix_hex}")
        if let Err(error) = prefix_sent {
          abort_process(handle)
          return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, error_message(error))
        }
        let prefix_read = read_exec_response(handle, total, output_limit)
        if let Err(error) = prefix_read {
          abort_process(handle)
          return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, error_message(error))
        }
        if let Ok(value) = prefix_read { total = value.total }
      }
      applicable += 1
      continue
    }
    if record_end >= 0 {
      if applicable >= record_end {
        break
      }
    }
    applicable += 1
    let now_result = time.monotonic()
    var now = started
    if let Ok(value) = now_result { now = value }
    if started > 0 and timeout_ms > 0 and (now - started) >= timeout_ms * 1000000 {
      abort_process(handle)
      let sep = " | "
      let joined_so_far = details.join(sep)
      let timeout_detail = if details.len() > 0 { f"file time exceeded {timeout_ms} ms; {joined_so_far}" } else { f"file time exceeded {timeout_ms} ms" }
      return make_eval("timeout", executed, skipped, passed, unsupported, divergent, clip(timeout_detail, 8000))
    }
    executed += 1
    let sql_hex = bytes.from_text(record.sql).hex()
    let sent = proto_send(handle, f"exec\tmain\t{sql_hex}")
    if let Err(error) = sent {
      abort_process(handle)
      return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, detail_with(details, error_message(error)))
    }
    let response_result = read_exec_response(handle, total, output_limit)
    if let Err(error) = response_result {
      abort_process(handle)
      return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, detail_with(details, error_message(error)))
    }
    var response = ExecResult(errored: false, message: "", extended: 0, column_counts: [], rows: [], total: total)
    if let Ok(value) = response_result { response = value }
    total = response.total

    if record.kind == "statement" {
      if record.expect == "error" {
        if response.errored {
          passed += 1
        } else {
          divergent += 1
          details += [f"line {record.line}: statement succeeded when error was expected"]
        }
      } else if response.errored {
        if contains_unsupported(response.message) {
          unsupported += 1
        } else if response.extended == 7 {
          limited += 1
        } else {
          divergent += 1
        }
        details += [clip(f"line {record.line}: statement ok failed: {response.message}", 300)]
      } else if response.column_counts.len() == 0 {
        abort_process(handle)
        return make_eval("crashed", executed, skipped, passed, unsupported, divergent,
                         f"line {record.line}: driver produced no result block for a statement")
      } else {
        passed += 1
      }
      continue
    }

    let required_error = expected_error(errors, row.id, record.line)
    if required_error != null {
      let wanted = required_error ?? ""
      if response.errored and response.message == wanted {
        passed += 1
      } else {
        divergent += 1
        details += [clip(f"line {record.line}: expected error [{wanted}], got [{response.message}]", 300)]
      }
      continue
    }

    if response.errored {
      if contains_unsupported(response.message) {
        unsupported += 1
      } else if response.extended == 7 {
        limited += 1
      } else {
        divergent += 1
      }
      details += [clip(f"line {record.line}: query failed: {response.message}", 300)]
      continue
    }
    if response.column_counts.len() != 1 {
      divergent += 1
      details += [f"line {record.line}: expected one result set, got {response.column_counts.len()}"]
      continue
    }
    if response.column_counts[0] != record.types.byte_len() {
      divergent += 1
      details += [f"line {record.line}: expected {record.types.byte_len()} columns, got {response.column_counts[0]}"]
      continue
    }
    let rendered = render_values(record.types, response.rows, record.sort)
    if let Err(message) = rendered {
      divergent += 1
      details += [clip(f"line {record.line}: {message}", 300)]
      continue
    }
    var values: List[Str] = []
    if let Ok(list) = rendered { values = list }
    let count = values.len()
    let computed_hash = md5_values(values)
    var record_bad = false
    var reason = ""
    if record.label != "" {
      if record.label in label_hashes {
        let previous = label_hashes.get(record.label) ?? ""
        if previous != computed_hash {
          record_bad = true
          reason += f"label {record.label} hash {computed_hash} differs from earlier {previous}; "
        }
      } else {
        label_hashes[record.label] = computed_hash
      }
    }
    if threshold > 0 and count > threshold {
      if record.expected.kind != "hash" {
        record_bad = true
        reason += f"line {record.line}: expected {record.expected.values.len()} literal values but result has {count} values requiring a hash; "
      } else {
        if record.expected.count != count {
          record_bad = true
          reason += f"line {record.line}: expected {record.expected.count} values, got {count}; "
        }
        if record.expected.hash != computed_hash {
          record_bad = true
          reason += f"line {record.line}: expected {record.expected.count} values hashing to {record.expected.hash}, got {count} values hashing to {computed_hash}; "
        }
      }
    } else if record.expected.kind == "hash" {
      record_bad = true
      reason += f"line {record.line}: expected a hash but result has {count} values below threshold {threshold}; "
    } else if record.expected.values != values {
      record_bad = true
      reason += f"line {record.line}: {first_diff(record.expected.values, values)}; "
    }
    if record_bad {
      divergent += 1
      details += [clip(reason, 300)]
    } else {
      passed += 1
    }
  }

  let sent_close = proto_send(handle, "close\tmain")
  if let Err(error) = sent_close {
    abort_process(handle)
    return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, error_message(error))
  }
  let close_result = read_simple_end(handle, total, output_limit)
  if let Err(error) = close_result {
    abort_process(handle)
    return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, error_message(error))
  }
  var closed = SimpleEnd(errored: false, message: "", total: total)
  if let Ok(value) = close_result { closed = value }
  total = closed.total
  if closed.errored {
    abort_process(handle)
    return make_eval("crashed", executed, skipped, passed, unsupported, divergent, f"close main failed: {closed.message}")
  }
  let closed_stdin = handle.close_stdin()
  if let Err(error) = closed_stdin {
    let mapped = map_process(error)
    abort_process(handle)
    return make_eval(error_outcome(mapped), executed, skipped, passed, unsupported, divergent, error_message(mapped))
  }
  let trailing = proto_read(handle, total, output_limit)
  if let Err(error) = trailing {
    abort_process(handle)
    return make_eval(error_outcome(error), executed, skipped, passed, unsupported, divergent, error_message(error))
  }
  var trailing_value = ProtoRead(line: null, total: total)
  if let Ok(value) = trailing { trailing_value = value }
  if trailing_value.line != null {
    abort_process(handle)
    return make_eval("crashed", executed, skipped, passed, unsupported, divergent, "driver printed output after close")
  }
  let waited = wait handle
  if let Err(error) = waited {
    let mapped = map_process(error)
    abort_process(handle)
    return make_eval(error_outcome(mapped), executed, skipped, passed, unsupported, divergent, error_message(mapped))
  }
  var status_ok = false
  var exit_code = -1
  if let Ok(status) = waited {
    status_ok = status.ok
    exit_code = status.exit_code() ?? -1
  }
  if !status_ok {
    return make_eval("crashed", executed, skipped, passed, unsupported, divergent, f"driver exited with status {exit_code}")
  }
  let joined = details.join(" | ")
  let outcome = if divergent > 0 { "divergent" } else if limited > 0 { "limited" } else if unsupported > 0 { "unsupported" } else if executed == 0 { "unsupported" } else { "pass" }
  let detail = if executed == 0 and divergent == 0 and unsupported == 0 and limited == 0 { "no applicable records" } else { clip(joined, 8000) }
  Eval(outcome: outcome, executed: executed, skipped: skipped, passed: passed, unsupported: unsupported, divergent: divergent, limited: limited, detail: detail)
}

proc evaluate_file(row: InvRow, path: Path, driver: DriverConfig, errors: List[ExpectedError], engine: Str,
                   timeout: Duration, timeout_ms: Int, output_limit: Int, db_dir: Path, in_memory: Bool,
                   record_start: Int, record_end: Int, prefix_statements: Bool) -> Eval {
  let parsed = sqllogictest.parse_file(path)
  if let Err(error) = parsed {
    return make_eval("crashed", 0, 0, 0, 0, 0, clip(f"parse: {sqllogictest.describe_error(error)}", 300))
  }
  var records: List[sqllogictest.SlqRecord] = []
  if let Ok(value) = parsed { records = value.records }
  let prepared = db_dir.mkdir()
  if let Err(error) = prepared {
    return make_eval("crashed", 0, 0, 0, 0, 0, clip(f"scratch directory failed: {error.message}", 300))
  }
  let safe_id = row.id.replace(":", with: "_").replace("/", with: "_")
  let db_path = if in_memory { p":memory:" } else { db_dir / (safe_id + ".db") }
  if !in_memory { reset_db(db_path) }
  let command = process.command_argv(driver.target, driver.argv)
  let spawned = process.spawn_duplex(command, timeout)
  match spawned {
    Ok(handle) => run_with_handle(handle, row, records, errors, engine, db_path, timeout_ms, output_limit, record_start, record_end, prefix_statements)
    Err(error) => {
      let mapped = map_process(error)
      make_eval(error_outcome(mapped), 0, 0, 0, 0, 0, clip(error_message(mapped), 300))
    }
  }
}

type ReceiptSqlite = {version: Str, source_id: Str}
type Receipt = {sqlite: ReceiptSqlite}

proc engine_info(kind: Str, driver: DriverConfig) -> Result[Str, Str] {
  if kind == "oracle" {
    let receipt_path = p".work/oracle/receipt.json"
    let raw = receipt_path.read_text()
    if let Err(error) = raw {
      return Err(f"cannot read {receipt_path.display()}: {error.message}")
    }
    var text = ""
    if let Ok(value) = raw { text = value }
    let decoded = json.decode(text)
    if let Err(error) = decoded {
      return Err(f"receipt JSON failed: {error.message}")
    }
    if let Ok(value) = decoded {
      let required = value.require(Receipt)
      if let Err(error) = required {
        return Err(f"receipt shape failed: {error.message}")
      }
      if let Ok(receipt) = required {
        return Ok(f"SQLite {receipt.sqlite.version} source_id {receipt.sqlite.source_id}")
      }
    }
    return Err("receipt unavailable")
  }
  let version_command = process.command_argv(driver.target, [driver.target.display(), "--version"], timeout: 10s)
  let captured = process.capture(version_command)
  if let Err(error) = captured {
    return Err(f"xsh --version failed: {error.message}")
  }
  if let Ok(result) = captured {
    if !result.status.ok {
      return Err("xsh --version exited nonzero")
    }
    if let Ok(text) = result.stdout.utf8() {
      return Ok(text.trim())
    }
    return Err("xsh --version output is not UTF-8")
  }
  Err("xsh --version unavailable")
}

proc read_inventory(path: Path) -> Result[List[InvRow], Str] {
  let opened = path.read_text()
  if let Err(error) = opened {
    return Err(f"cannot read {path.display()}: {error.message}")
  }
  var text = ""
  if let Ok(value) = opened { text = value }
  let raw = text.split("\n")
  var rows: List[InvRow] = []
  var seen: Map[Bool] = {}
  for index in range(raw.len()) {
    let line = raw[index]
    if line == "" or line.starts_with("#") { continue }
    let fields = line.split(separator: "\t")
    if fields.len() != 10 {
      return Err(f"{path.display()}:{index + 1}: expected 10 columns, found {fields.len()}")
    }
    let id = fields[0]
    if id in seen {
      return Err(f"{path.display()}:{index + 1}: duplicate id {id}")
    }
    seen[id] = true
    let statements = fields[4].parse_int() ?? -1
    let queries = fields[5].parse_int() ?? -1
    if statements < 0 or queries < 0 {
      return Err(f"{path.display()}:{index + 1}: invalid counts")
    }
    rows += [InvRow(id: id, source_revision: fields[1], path: fields[2], sha256: fields[3],
                    statements: statements, queries: queries, unit: fields[6],
                    capability: fields[7], disposition: fields[8], reason: fields[9])]
  }
  Ok(rows)
}

proc find_corpus(explicit: Str) -> Result[Path, Str] {
  if explicit != "" {
    let path = fp"{explicit}"
    if path.exists() ?? false { return Ok(path) }
    return Err(f"corpus root does not exist: {explicit}")
  }
  let local = p".work/src/sqllogictest"
  if local.exists() ?? false { return Ok(local) }
  let worktree = p"../../src/sqllogictest"
  if worktree.exists() ?? false { return Ok(worktree) }
  Err("cannot locate pinned sqllogictest corpus (use --corpus)")
}

proc find_tool(name: Str) -> Path {
  let configured = env.get(if name == "xsh" { "XSQLITE_NATIVE_XSH" } else { "XSHT_BIN" }) ?? ""
  if configured != "" { return fp"{configured}" }
  let candidates: List[Path] = [p".work/tools/xsh", p"../../tools/xsh"]
  for candidate in candidates {
    if candidate.exists() ?? false { return candidate }
  }
  let exe_result = applet.current_exe()
  if let Ok(exe) = exe_result {
    let sibling = exe.parent() / name
    if sibling.exists() ?? false { return sibling }
  }
  p"../../tools/xsh"
}

pure tsv_safe(text: Str) -> Str {
  text.replace("\t", with: " ").replace("\n", with: " ").replace("\r", with: " ")
}

pure not_run_eval() -> Eval {
  make_eval("not-run", 0, 0, 0, 0, 0, "not selected")
}

let main_clock = time.monotonic()
var main_started = 0
match main_clock {
  Ok(value) => { main_started = value },
  Err(_) => {},
}

var driver_kind = ""
var out_arg = ""
var inventory_arg = ""
var corpus_arg = ""
var selectors: List[Str] = []
var select_all = false
var in_memory = false
var timeout_ms = DEFAULT_FILE_TIMEOUT_MS
var output_limit = DEFAULT_OUTPUT_LIMIT
var engine_name = DEFAULT_ENGINE_NAME
var record_start = 0
var record_end = -1
var prefix_statements = false
var render_fixture_arg = ""
var index = 0
while index < args.len() {
  let arg = args[index]
  if arg == "--driver" or arg == "--out" or arg == "--inventory" or arg == "--corpus"
     or arg == "--select" or arg == "--file-timeout-ms" or arg == "--output-limit" or arg == "--engine-name"
     or arg == "--records" or arg == "--render-fixture" {
    if index + 1 >= args.len() {
      eprint f"run: {arg} needs a value"
      exit 2
    }
    let value = args[index + 1]
    index += 2
    if arg == "--driver" { driver_kind = value } else if arg == "--out" { out_arg = value } else if arg == "--inventory" { inventory_arg = value } else if arg == "--corpus" { corpus_arg = value } else if arg == "--select" { selectors += [value] } else if arg == "--engine-name" { engine_name = value } else if arg == "--render-fixture" { render_fixture_arg = value } else if arg == "--records" {
      let parts = value.split(separator: ":")
      let start_value = if parts.len() == 2 { parts[0].parse_int() ?? -1 } else { -1 }
      let end_value = if parts.len() == 2 { parts[1].parse_int() ?? -2 } else { -2 }
      if start_value < 0 or end_value <= start_value {
        eprint f"run: --records must be START:END with 0 <= START < END: {value}"
        exit 2
      }
      record_start = start_value
      record_end = end_value
    } else if arg == "--file-timeout-ms" {
      let parsed = value.parse_int() ?? -1
      if parsed <= 0 {
        eprint f"run: --file-timeout-ms must be positive: {value}"
        exit 2
      }
      timeout_ms = parsed
    } else if arg == "--output-limit" {
      let parsed = value.parse_int() ?? -1
      if parsed <= 0 {
        eprint f"run: --output-limit must be positive: {value}"
        exit 2
      }
      output_limit = parsed
    }
  } else if arg == "--prefix-statements" {
    prefix_statements = true
    index += 1
  } else if arg == "--memory" {
    in_memory = true
    index += 1
  } else if arg == "--all" {
    select_all = true
    index += 1
  } else if arg == "--help" {
    print "usage: run.xsh --driver oracle|native [--out FILE] [--inventory FILE] [--corpus DIR] [--select ID_OR_PATH ...] [--all] [--memory] [--file-timeout-ms N] [--output-limit N] [--records START:END] [--prefix-statements]"
    exit 0
  } else {
    eprint f"run: unknown argument: {arg}"
    exit 2
  }
}
if render_fixture_arg != "" {
  let fixture_path = fp"{render_fixture_arg}"
  match fixture_path.read_text() {
    Err(error) => {
      eprint f"run: cannot read render fixture {render_fixture_arg}: {error.message}"
      exit 1
    },
    Ok(text) => {
      var cases = 0
      var mismatches = 0
      var line_number = 0
      for line in text.split("\n") {
        line_number += 1
        if line == "" or line.starts_with("#") { continue }
        let fields = line.split(separator: "\t")
        if fields.len() != 4 {
          eprint f"run: render fixture line {line_number} needs 4 tab fields"
          exit 2
        }
        var rows: List[List[Str]] = []
        for row_text in fields[2].split(separator: ";") {
          var cells: List[Str] = []
          for cell in row_text.split(separator: ",") {
            cells += [cell]
          }
          rows += [cells]
        }
        cases += 1
        match render_values(fields[1], rows, fields[0]) {
          Err(message) => {
            mismatches += 1
            print f"render fixture line {line_number}: render error: {message}"
          },
          Ok(values) => {
            let digest = md5_values(values)
            if digest != fields[3] {
              mismatches += 1
              print f"render fixture line {line_number}: digest {digest} expected {fields[3]}"
            }
          },
        }
      }
      print f"render fixture cases={cases} mismatches={mismatches}"
      if mismatches > 0 { exit 1 }
      exit 0
    },
  }
}
if driver_kind != "oracle" and driver_kind != "native" {
  eprint "run: --driver oracle|native is required"
  exit 2
}

let inventory_path = if inventory_arg == "" { p"conformance/cases.tsv" } else { fp"{inventory_arg}" }
var rows: List[InvRow] = []
match read_inventory(inventory_path) {
  Ok(value) => { rows = value },
  Err(error) => {
    eprint f"run: {error}"
    exit 1
  },
}
if rows.len() == 0 {
  eprint f"run: inventory has no rows: {inventory_path.display()}"
  exit 1
}
var corpus_revision = rows[0].source_revision
if corpus_revision == "" { corpus_revision = DEFAULT_REVISION }

var corpus_root = p"."
match find_corpus(corpus_arg) {
  Ok(value) => { corpus_root = value },
  Err(error) => {
    eprint f"run: {error}"
    exit 1
  },
}

var selected: List[InvRow] = []
if select_all {
  selected = rows
} else {
  if selectors.len() == 0 {
    eprint "run: no --select or --all given"
    exit 2
  }
  for row in rows {
    var matched = false
    for selector in selectors {
      if selector == row.id or selector == row.path or ("test/" + selector) == row.path {
        matched = true
      }
    }
    if matched { selected += [row] }
  }
  for selector in selectors {
    var matched = false
    for row in rows {
      if selector == row.id or selector == row.path or ("test/" + selector) == row.path {
        matched = true
      }
    }
    if !matched {
      eprint f"run: missing inventory row for selector: {selector}"
      exit 1
    }
  }
}

var driver = DriverConfig(kind: "oracle", target: p".work/oracle/adapter", argv: [])
var native_entry = p"src/cli/main.xsh"
var missing_entry = false
if driver_kind == "oracle" {
  let override = env.get("XSQLITE_ORACLE_DRIVER") ?? ""
  let target = if override != "" { fp"{override}" } else { p".work/oracle/adapter" }
  driver = DriverConfig(kind: "oracle", target: target, argv: [target.display()])
} else {
  let xsh_path = find_tool("xsh")
  let entry_override = env.get("XSQLITE_NATIVE_ENTRY") ?? ""
  native_entry = if entry_override != "" { fp"{entry_override}" } else { p"src/cli/main.xsh" }
  driver = DriverConfig(kind: "native", target: xsh_path, argv: [xsh_path.display(), native_entry.display()])
  if !(native_entry.exists() ?? false) { missing_entry = true }
}

var engine_revision = ""
match engine_info(driver_kind, driver) {
  Ok(value) => { engine_revision = value },
  Err(error) => {
    eprint f"run: {error}"
    exit 1
  },
}

var expected_errors: List[ExpectedError] = []
match read_expected_errors(p"conformance/expected_errors.tsv") {
  Ok(value) => { expected_errors = value },
  Err(error) => {
    eprint f"run: {error}"
    exit 1
  },
}

let timeout = timeout_ms * 1ms
let db_dir = p".work/tmp/conformance" / driver_kind
var results: Map[Eval] = {}
for row in selected {
  if row.disposition == "unreviewed" or row.disposition == "excluded" {
    results[row.path] = make_eval("unsupported", 0, 0, 0, 0, 0, f"disposition {row.disposition} refuses pass")
    continue
  }
  if missing_entry {
    results[row.path] = make_eval("crashed", 0, 0, 0, 0, 0, f"missing native entry: {native_entry.display()}")
    continue
  }
  let file_path = corpus_root / row.path
  if !(file_path.exists() ?? false) {
    results[row.path] = make_eval("crashed", 0, 0, 0, 0, 0, f"missing corpus file: {row.path}")
    continue
  }
  let evaluated = evaluate_file(row, file_path, driver, expected_errors, engine_name, timeout, timeout_ms, output_limit, db_dir, in_memory, record_start, record_end, prefix_statements)
  results[row.path] = evaluated
  print f"run: file {row.id} outcome={evaluated.outcome} executed={evaluated.executed} passed={evaluated.passed} divergent={evaluated.divergent}"
}

let out_path = if out_arg == "" { fp".work/conformance/{driver_kind}.tsv" } else { fp"{out_arg}" }
let driver_description = driver.argv.join(" ")
var report_lines: List[Str] = [
  f"# engine\t{driver_kind}",
  f"# engine_revision\t{tsv_safe(engine_revision)}",
  f"# corpus_revision\t{tsv_safe(corpus_revision)}",
  f"# driver\t{tsv_safe(driver_description)}",
  "# id\tpath\tdisposition\tunit\tcapability\toutcome\texecuted\tskipped\tpassed\tunsupported\tdivergent\tlimited\tdetail"
]
var outcome_counts: Map[Int] = {}
var selected_count = 0
var failing: List[Str] = []
for row in rows {
  var evaluated = not_run_eval()
  let in_results = row.path in results
  if in_results {
    evaluated = results.get(row.path) ?? not_run_eval()
    selected_count += 1
    if evaluated.outcome != "pass" {
      failing += [f"{row.id}\t{evaluated.outcome}\t{tsv_safe(evaluated.detail)}"]
    }
  }
  outcome_counts[evaluated.outcome] = (outcome_counts.get(evaluated.outcome) ?? 0) + 1
  let line = [row.id, row.path, row.disposition, row.unit, row.capability, evaluated.outcome,
              f"{evaluated.executed}", f"{evaluated.skipped}", f"{evaluated.passed}",
              f"{evaluated.unsupported}", f"{evaluated.divergent}", f"{evaluated.limited}", tsv_safe(evaluated.detail)].join("\t")
  report_lines += [line]
}
match out_path.parent().mkdir() {
  Ok(_) => {},
  Err(error) => {
    eprint f"run: cannot create report directory: {error.message}"
    exit 1
  },
}
match out_path.write_atomic(report_lines.join("\n") + "\n") {
  Ok(_) => {},
  Err(error) => {
    eprint f"run: cannot write report: {error.message}"
    exit 1
  },
}
print f"run: driver={driver_kind} rows={rows.len()} selected={selected_count} report={out_path.display()}"
for {key, value} in outcome_counts {
  print f"run: outcome {key}={value}"
}
for failure in failing {
  print f"run: failure {failure}"
}
let end_clock = time.monotonic()
var ended = main_started
if let Ok(value) = end_clock { ended = value }
let elapsed_ms = if ended >= main_started { (ended - main_started) / 1000000 } else { 0 }
print f"run: elapsed_ms={elapsed_ms}"
if failing.len() > 0 { exit 1 }
exit 0
