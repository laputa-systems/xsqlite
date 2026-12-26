##! Reference comparison of src/cli/main.xsh against SQLite 3.54.1 over the adapter protocol: typed cells, bindings, column names, unsupported statements, errors, malformed input and a negative control.

use bytes
use process
use sqlite
use src.contracts.value

const DRIVER_ENTRY = "src/cli/main.xsh"
const MAX_LINE_CELLS = 1048576
const SEED = 20261225

type SqlCell = Union[Int, Float, Str, Bytes]?
type OracleParam = Union[Int, Float, Str, Bytes, Bool]?
type DriverBlock = {columns: List[Bytes], rows: List[List[value.Value]], changes: Int, last_rowid: Int}
type DriverResponse = {blocks: List[DriverBlock], errored: Bool, primary: Int, extended: Int, message: Str}
type Tally = {comparisons: Int, mismatches: Int, details: List[Str]}
type OracleOutcome = {ok: Bool, error: Str, columns: List[Str], rows: List[List[SqlCell]]}
type DrawInt = {value: Int, state: Int}
type GenOut = {sql: Str, state: Int}
type BindValue = {label: Str, field: Str, oracle: OracleParam}
type UnsupportedCase = {sql: Str, feature: Str}
type QueryCase = {label: Str, sql: Str}
type MalformedCase = {label: Str, input: Bytes, ends: Int}

pure zero_tally() -> Tally {
  Tally(comparisons: 0, mismatches: 0, details: [])
}

proc add_tally(a: Tally, b: Tally) -> Tally {
  var details = a.details
  for item in b.details {
    if details.len() < 20 {
      details += [item]
    }
  }
  Tally(comparisons: a.comparisons + b.comparisons, mismatches: a.mismatches + b.mismatches, details: details)
}

proc record_mismatch(tally_in: Tally, label: Str, detail: Str) -> Tally {
  var details = tally_in.details
  if details.len() < 20 {
    details += [f"{label}: {detail}"]
  }
  Tally(comparisons: tally_in.comparisons, mismatches: tally_in.mismatches + 1, details: details)
}

proc compare_values(tally_in: Tally, label: Str, expected: value.Value, actual: value.Value) -> Tally {
  let comparisons = tally_in.comparisons + 1
  if same_value(expected, actual) {
    Tally(comparisons: comparisons, mismatches: tally_in.mismatches, details: tally_in.details)
  } else {
    record_mismatch(Tally(comparisons: comparisons, mismatches: tally_in.mismatches, details: tally_in.details), label, f"expected {show_value(expected)} got {show_value(actual)}")
  }
}

proc compare_bytes(tally_in: Tally, label: Str, expected: Bytes, actual: Bytes) -> Tally {
  let comparisons = tally_in.comparisons + 1
  if expected == actual {
    Tally(comparisons: comparisons, mismatches: tally_in.mismatches, details: tally_in.details)
  } else {
    record_mismatch(Tally(comparisons: comparisons, mismatches: tally_in.mismatches, details: tally_in.details), label, f"expected bytes {expected.hex()} got {actual.hex()}")
  }
}

proc compare_int(tally_in: Tally, label: Str, expected: Int, actual: Int) -> Tally {
  let comparisons = tally_in.comparisons + 1
  if expected == actual {
    Tally(comparisons: comparisons, mismatches: tally_in.mismatches, details: tally_in.details)
  } else {
    record_mismatch(Tally(comparisons: comparisons, mismatches: tally_in.mismatches, details: tally_in.details), label, f"expected {expected} got {actual}")
  }
}

proc compare_text(tally_in: Tally, label: Str, expected: Str, actual: Str) -> Tally {
  compare_bytes(tally_in, label, bytes.from_text(expected), bytes.from_text(actual))
}

pure real_bits(real_value: Float) -> Bytes {
  bytes.pack_float(real_value, "binary64", "big") ?? b""
}

pure same_value(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right {
      value.SqlNull => true
      else => false
    },
    value.SqlInt(li) => match right {
      value.SqlInt(ri) => li == ri
      else => false
    },
    value.SqlReal(lr) => match right {
      value.SqlReal(rr) => real_bits(lr) == real_bits(rr)
      else => false
    },
    value.SqlText(ld) => match right {
      value.SqlText(rd) => ld == rd
      else => false
    },
    value.SqlBlob(ld) => match right {
      value.SqlBlob(rd) => ld == rd
      else => false
    }
  }
}

pure show_value(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL",
    value.SqlInt(integer) => f"INT:{integer}",
    value.SqlReal(real_value) => f"REAL:{real_bits(real_value).hex()}",
    value.SqlText(data) => f"TEXT:{data.hex()}",
    value.SqlBlob(data) => f"BLOB:{data.hex()}"
  }
}

pure hex_nibble(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { return byte - 48 }
  if byte >= 97 and byte <= 102 { return byte - 87 }
  -1
}

proc decode_lower_hex(text: Str) -> Result[Bytes] {
  if text.byte_len() % 2 != 0 { fail f"odd hex length {text.byte_len()}" }
  var data: List[Int] = []
  var index = 0
  while index < text.byte_len() {
    let high = hex_nibble(text.byte_at(index) ?? -1)
    let low = hex_nibble(text.byte_at(index + 1) ?? -1)
    if high < 0 or low < 0 { fail "invalid lowercase hex digit" }
    data += [high * 16 + low]
    index += 2
  }
  match bytes.from_ints(data) {
    Ok(result) => Ok(result),
    Err(_) => fail "hex bytes failed"
  }
}

proc decode_cell(text: Str) -> Result[value.Value] {
  if text == "n" { return Ok(value.SqlNull) }
  if text.byte_len() == 0 { fail "empty protocol cell" }
  let prefix = text.byte_at(0) ?? 0
  let rest = text.byte_slice(1)
  if prefix == 105 {
    match rest.parse_int() {
      Ok(integer) => return Ok(value.SqlInt(integer)),
      Err(_) => fail f"bad integer cell {text}"
    }
  }
  if prefix == 102 {
    if rest.byte_len() != 16 { fail f"bad float cell width {text}" }
    let bits = decode_lower_hex(rest)?
    match bytes.unpack_float(bits, offset: 0, format: "binary64", endian: "big") {
      Ok(real_value) => return Ok(value.SqlReal(real_value)),
      Err(_) => fail f"bad float cell bits {text}"
    }
  }
  if prefix == 116 {
    let data = decode_lower_hex(rest)?
    return Ok(value.SqlText(data))
  }
  if prefix == 98 {
    let data = decode_lower_hex(rest)?
    return Ok(value.SqlBlob(data))
  }
  fail f"unknown cell prefix {prefix}"
}

proc read_line(handle: ProcessHandle) -> Result[Str?] {
  let raw = handle.read_stdout_line(max_bytes: MAX_LINE_CELLS)?
  if raw == null { return Ok(null) }
  let text = (raw ?? b"").utf8()?
  Ok(text)
}

proc read_response(handle: ProcessHandle) -> Result[DriverResponse] {
  var blocks: List[DriverBlock] = []
  var errored = false
  var primary = 0
  var extended = 0
  var message = ""
  var columns: List[Bytes] = []
  var rows: List[List[value.Value]] = []
  var in_block = false
  loop {
    let maybe = read_line(handle)?
    if maybe == null { fail "driver closed output before end" }
    let line = maybe
    let fields = line.split(separator: "\t")
    let tag = fields[0]
    if tag == "end" {
      if fields.len() != 1 { fail "end takes no fields" }
      if in_block { fail "driver ended result block without done" }
      return Ok(DriverResponse(blocks: blocks, errored: errored, primary: primary, extended: extended, message: message))
    }
    if tag == "cols" {
      if errored or in_block { fail "driver columns out of order" }
      var names: List[Bytes] = []
      var index = 1
      while index < fields.len() {
        names += [decode_lower_hex(fields[index])?]
        index += 1
      }
      columns = names
      rows = []
      in_block = true
      continue
    }
    if tag == "row" {
      if !in_block or errored { fail "driver row outside result block" }
      var cells: List[value.Value] = []
      var index = 1
      while index < fields.len() {
        cells += [decode_cell(fields[index])?]
        index += 1
      }
      if cells.len() != columns.len() { fail "driver row width mismatch" }
      rows += [cells]
      continue
    }
    if tag == "done" {
      if !in_block or errored or fields.len() != 3 { fail "malformed driver done line" }
      let changes = fields[1].parse_int()
      let last_rowid = fields[2].parse_int()
      if changes is Err(_) or last_rowid is Err(_) { fail "driver done fields are not integers" }
      blocks += [DriverBlock(columns: columns, rows: rows, changes: changes ?? 0, last_rowid: last_rowid ?? 0)]
      in_block = false
      continue
    }
    if tag == "err" {
      if fields.len() != 4 { fail "malformed driver err line" }
      if !errored and in_block { in_block = false }
      primary = fields[1].parse_int() ?? -1
      extended = fields[2].parse_int() ?? -1
      message = (decode_lower_hex(fields[3])?).utf8()?
      errored = true
      continue
    }
    fail f"unknown driver line: {line}"
  }
  fail "unreachable"
}

proc send_line(handle: ProcessHandle, line: Str) -> Result[Unit] {
  let data = bytes.from_text(line + "\n")
  var offset = 0
  while offset < data.len() {
    let remaining = data.len() - offset
    let length = if remaining > 65536 { 65536 } else { remaining }
    let written = handle.write_stdin(data.slice(offset: offset, length: length))?
    if written <= 0 { fail "driver stdin accepted no bytes" }
    offset += written
  }
  Ok(())
}

proc exec_protocol(handle: ProcessHandle, conn: Str, sql: Str, fields: List[Str]) -> Result[DriverResponse] {
  var line = f"exec\t{conn}\t{bytes.from_text(sql).hex()}"
  for field in fields {
    line += "\t" + field
  }
  send_line(handle, line)?
  read_response(handle)
}

proc open_protocol(handle: ProcessHandle, conn: Str, path_hex: Str, mode: Str) -> Result[DriverResponse] {
  send_line(handle, f"open\t{conn}\t{path_hex}\t{mode}")?
  read_response(handle)
}

proc close_protocol(handle: ProcessHandle, conn: Str) -> Result[DriverResponse] {
  send_line(handle, f"close\t{conn}")?
  read_response(handle)
}

proc driver_exe() -> Result[Path] {
  let current = applet.current_exe()
  match current {
    Ok(path) => Ok(path),
    Err(_) => Ok(p".work/tools/xsh")
  }
}

proc spawn_driver() -> Result[ProcessHandle] {
  let exe = driver_exe()?
  let command = process.command_argv(exe, [exe.display(), DRIVER_ENTRY])
  process.spawn_duplex(command, 900s)
}

proc sqlite_core(message: Str) -> Str {
  let marker = "SQL logic error: "
  let at = message.find(marker)
  if at != null {
    let start = (at ?? 0) + marker.byte_len()
    if start <= message.byte_len() { return message.byte_slice(offset: start) }
  }
  message
}

pure safe_expr(expr: Str) -> Str {
  f"typeof({expr}), CASE WHEN typeof({expr}) = 'real' THEN CASE WHEN {expr} > 1.7976931348623157e308 THEN 'posinf' WHEN {expr} < -1.7976931348623157e308 THEN 'neginf' ELSE {expr} END WHEN typeof({expr}) = 'integer' THEN {expr} ELSE NULL END, CASE WHEN typeof({expr}) = 'text' THEN lower(hex(CAST({expr} AS BLOB))) WHEN typeof({expr}) = 'blob' THEN lower(hex({expr})) ELSE '' END"
}

proc oracle_query(db: SqliteDb, sql: Str, params: List[OracleParam]) -> OracleOutcome {
  match db.query(sql, params) {
    Ok(result) => OracleOutcome(ok: true, error: "", columns: result.columns, rows: result.rows),
    Err(error) => OracleOutcome(ok: false, error: sqlite_core(error.message), columns: [], rows: [])
  }
}

proc oracle_safe(db: SqliteDb, exprs: List[Str], params: List[OracleParam]) -> OracleOutcome {
  var pieces: List[Str] = []
  for expr in exprs {
    pieces += [safe_expr(expr)]
  }
  oracle_query(db, "SELECT " + pieces.join(", "), params)
}

proc oracle_safe_value(type_cell: SqlCell, value_cell: SqlCell, hex_cell: SqlCell) -> Result[value.Value] {
  let type_any: Any = type_cell
  if type_any is Str {
    let type_text = type_any
    if type_text == "null" { return Ok(value.SqlNull) }
    if type_text == "integer" {
      let value_any: Any = value_cell
      if value_any is Int { return Ok(value.SqlInt(value_any)) }
      fail "oracle integer has wrong cell type"
    }
    if type_text == "real" {
      let value_any: Any = value_cell
      if value_any is Float { return Ok(value.SqlReal(value_any)) }
      if value_any is Str {
        if value_any == "posinf" {
          let bits = bytes.from_ints([127, 240, 0, 0, 0, 0, 0, 0])?
          let real_value = bytes.unpack_float(bits, offset: 0, format: "binary64", endian: "big")?
          return Ok(value.SqlReal(real_value))
        }
        if value_any == "neginf" {
          let bits = bytes.from_ints([255, 240, 0, 0, 0, 0, 0, 0])?
          let real_value = bytes.unpack_float(bits, offset: 0, format: "binary64", endian: "big")?
          return Ok(value.SqlReal(real_value))
        }
      }
      fail "oracle real has wrong cell type"
    }
    if type_text == "text" or type_text == "blob" {
      let hex_any: Any = hex_cell
      if hex_any is Str {
        let data = decode_lower_hex(hex_any)?
        if type_text == "text" { return Ok(value.SqlText(data)) }
        return Ok(value.SqlBlob(data))
      }
      fail "oracle hex cell is not text"
    }
    fail f"unknown oracle type {type_text}"
  }
  fail "oracle type cell is not text"
}

proc cell_to_value(cell: SqlCell) -> Result[value.Value] {
  if cell == null { return Ok(value.SqlNull) }
  let dynamic: Any = cell
  if dynamic is Int { return Ok(value.SqlInt(dynamic)) }
  if dynamic is Float { return Ok(value.SqlReal(dynamic)) }
  if dynamic is Str { return Ok(value.SqlText(bytes.from_text(dynamic))) }
  if dynamic is Bytes { return Ok(value.SqlBlob(dynamic)) }
  fail "oracle cell has unknown type"
}

proc oracle_safe_values(row: List[SqlCell], width: Int) -> Result[List[value.Value]] {
  var values: List[value.Value] = []
  var index = 0
  while index < width {
    let base = index * 3
    if base + 2 >= row.len() { fail "oracle safe row too short" }
    values += [oracle_safe_value(row[base], row[base + 1], row[base + 2])?]
    index += 1
  }
  Ok(values)
}

proc compare_block_columns(tally_in: Tally, label: Str, block: DriverBlock, oracle_columns: List[Str]) -> Tally {
  var tally = compare_int(tally_in, f"{label}.column_count", oracle_columns.len(), block.columns.len())
  var index = 0
  while index < oracle_columns.len() and index < block.columns.len() {
    tally = compare_bytes(tally, f"{label}.column{index}", bytes.from_text(oracle_columns[index]), block.columns[index])
    index += 1
  }
  tally
}

proc compare_block_rows(tally_in: Tally, label: Str, block: DriverBlock, oracle_rows: List[List[value.Value]]) -> Tally {
  var tally = compare_int(tally_in, f"{label}.row_count", oracle_rows.len(), block.rows.len())
  var row_index = 0
  while row_index < oracle_rows.len() and row_index < block.rows.len() {
    let expected_row = oracle_rows[row_index]
    let actual_row = block.rows[row_index]
    tally = compare_int(tally, f"{label}.row{row_index}.width", expected_row.len(), actual_row.len())
    var cell_index = 0
    while cell_index < expected_row.len() and cell_index < actual_row.len() {
      tally = compare_values(tally, f"{label}.row{row_index}.cell{cell_index}", expected_row[cell_index], actual_row[cell_index])
      cell_index += 1
    }
    row_index += 1
  }
  tally
}

proc check_expr_query(handle: ProcessHandle, db: SqliteDb, label: Str, exprs: List[Str], fields: List[Str], oracle_params: List[OracleParam], tally_in: Tally) -> Result[Tally] {
  let sql = "SELECT " + exprs.join(", ")
  let response = exec_protocol(handle, "m", sql, fields)?
  let safe = oracle_safe(db, exprs, oracle_params)
  var tally = tally_in
  if !safe.ok {
    if !response.errored {
      return Ok(record_mismatch(tally, label, f"oracle error [{safe.error}] but driver succeeded"))
    }
    tally = compare_int(tally, f"{label}.primary", 1, response.primary)
    tally = compare_int(tally, f"{label}.extended", 1, response.extended)
    tally = compare_text(tally, f"{label}.message", safe.error, response.message)
    return Ok(tally)
  }
  if response.errored {
    return Ok(record_mismatch(tally, label, f"driver error [{response.message}] primary={response.primary} extended={response.extended}"))
  }
  if response.blocks.len() != 1 {
    return Ok(record_mismatch(tally, label, f"expected one result block, got {response.blocks.len()}"))
  }
  let block = response.blocks[0]
  let names = oracle_query(db, sql + " LIMIT 0", oracle_params)
  if !names.ok {
    return Ok(record_mismatch(tally, label, f"oracle column query failed: {names.error}"))
  }
  tally = compare_block_columns(tally, f"{label}.columns", block, names.columns)
  if safe.rows.len() != 1 {
    return Ok(record_mismatch(tally, label, f"oracle safe query returned {safe.rows.len()} rows"))
  }
  let expected_row = oracle_safe_values(safe.rows[0], exprs.len())?
  tally = compare_block_rows(tally, f"{label}.rows", block, [expected_row])
  Ok(tally)
}

proc check_plain_query(handle: ProcessHandle, db: SqliteDb, label: Str, sql: Str, tally_in: Tally) -> Result[Tally] {
  let response = exec_protocol(handle, "m", sql, [])?
  let oracle = oracle_query(db, sql, [])
  var tally = tally_in
  if !oracle.ok {
    return Ok(record_mismatch(tally, label, f"oracle failed: {oracle.error}"))
  }
  if response.errored {
    return Ok(record_mismatch(tally, label, f"driver error [{response.message}]"))
  }
  if response.blocks.len() != 1 {
    return Ok(record_mismatch(tally, label, f"expected one result block, got {response.blocks.len()}"))
  }
  let names = oracle_query(db, sql + " LIMIT 0", [])
  if !names.ok {
    return Ok(record_mismatch(tally, label, f"oracle names failed: {names.error}"))
  }
  var expected_rows: List[List[value.Value]] = []
  for row in oracle.rows {
    var converted: List[value.Value] = []
    for cell in row {
      converted += [cell_to_value(cell)?]
    }
    expected_rows += [converted]
  }
  tally = compare_block_columns(tally, f"{label}.columns", response.blocks[0], names.columns)
  tally = compare_block_rows(tally, f"{label}.rows", response.blocks[0], expected_rows)
  Ok(tally)
}

proc check_error_sql(handle: ProcessHandle, db: SqliteDb, label: Str, sql: Str, tally_in: Tally) -> Result[Tally] {
  let response = exec_protocol(handle, "m", sql, [])?
  let oracle = oracle_query(db, sql, [])
  var tally = tally_in
  if oracle.ok {
    return Ok(record_mismatch(tally, label, "oracle accepted the error case"))
  }
  if !response.errored {
    return Ok(record_mismatch(tally, label, f"driver accepted the error case; oracle said [{oracle.error}]"))
  }
  tally = compare_int(tally, f"{label}.primary", 1, response.primary)
  tally = compare_int(tally, f"{label}.extended", 1, response.extended)
  tally = compare_text(tally, f"{label}.message", oracle.error, response.message)
  Ok(tally)
}

const CURATED_EXPRS: List[Str] = [
  "NULL", "0", "1", "-1", "42", "9223372036854775807", "-9223372036854775808",
  "0.0", "1.5", "-2.5", "1e308", "-1e308", "1e999", "-1e999",
  "'abc'", "''", "'a b'", "'a''b'", "'é😀'", "X''", "X'00ff'", "X'610062'",
  "CAST(X'610062' AS TEXT)", "CAST(X'8081' AS TEXT)", "TRUE", "FALSE",
  "1 + 2", "7 / 2", "7 / 2.0", "7 % 3", "-7 % 3", "1 / 0", "1.0 / 0", "0.0 / 0.0",
  "'a' || 'b'", "1 || 2", "1 << 3", "8 >> 2", "~0", "5 & 3", "5 | 2",
  "1 + 2 * 3", "1e308 * 10", "1e308 + 1e308", "-1e308 - 1e308", "1e999 - 1e999",
  "abs(-5)", "abs(-5.5)", "abs(NULL)", "abs('-12')", "abs('12abc')",
  "1 = 1", "1 = 1.0", "1 = '1'", "'1' = 1", "NULL = NULL", "1 <> 2", "1 < 2", "2 <= 2", "3 > 2", "3 >= 4",
  "NULL IS NULL", "1 IS 1.0", "1 IS NOT '1'", "NULL IS NOT NULL",
  "2 BETWEEN 1 AND 3", "2 NOT BETWEEN 1 AND 3", "NULL BETWEEN 1 AND 3",
  "1 IN (1, 2, 3)", "1 IN (NULL, 1)", "2 IN (NULL, 1)", "1 NOT IN (2, 3)", "1 IN ()",
  "NOT 0", "NOT 1", "NOT NULL", "1 AND 0", "0 OR 1", "NULL AND 0", "NULL OR 1",
  "0 AND abs(-9223372036854775808)", "1 OR abs(-9223372036854775808)",
  "CASE WHEN 1 THEN 'a' ELSE 'b' END", "CASE 2 WHEN 1 THEN 'a' WHEN 2 THEN 'b' ELSE 'c' END",
  "CASE NULL WHEN NULL THEN 1 ELSE 2 END", "CASE WHEN 0 THEN 1 END",
  "CAST('12' AS INTEGER)", "CAST('12.5' AS REAL)", "CAST(1.9 AS INTEGER)", "CAST('abc' AS INTEGER)",
  "CAST(X'610062' AS TEXT)", "CAST(1e999 AS TEXT)", "CAST('1' AS BLOB)",
  "'A' = 'a' COLLATE NOCASE", "'a  ' = 'a' COLLATE RTRIM", "'a' < 'b'",
  "'abc' LIKE 'A%'", "'abc' NOT LIKE 'x%'", "NULL LIKE 'a'", "'abc' GLOB 'a*'",
  "'a_c' LIKE 'a!_c' ESCAPE '!'", "'abc' GLOB 'a?c'",
  "char(65, 66)", "char(0)", "char(233)", "hex('abc')", "hex(X'00ff')", "hex(char(0))",
  "quote(NULL)", "quote('a''b')", "quote(X'00ff')", "quote(0.0)", "quote(-0.0)", "quote(1e999)", "quote(123)",
  "length('é😀')", "octet_length('é😀')", "length(X'00ff')", "octet_length(X'00ff')", "length(char(0))",
  "lower('AbC')", "upper('AbC')", "instr('abcabc', 'bc')", "instr('abc', 'z')",
  "replace('aaa', 'a', 'bb')", "replace('abc', '', 'x')",
  "substr('abcdef', 2, 3)", "substring('abcdef', -3)", "substr('abcdef', 0, 2)", "substr('abcdef', 2, -1)",
  "trim('  x  ')", "ltrim('xxa', 'x')", "rtrim('axx', 'x')", "trim('xxaxx', 'x')",
  "round(2.5)", "round(2.567, 2)", "round(-2.5)", "round(1e999)", "round('12.345', 1)",
  "nullif(1, 1)", "nullif(1, 2)", "coalesce(NULL, 1, 2)", "coalesce(NULL, NULL)",
  "ifnull(NULL, 'x')", "ifnull(1, 'x')", "iif(1, 'a', 'b')", "iif(0, 'a', 'b')", "iif(0, 'a')",
  "min(3, 1, 2)", "max(3, 1, 2)", "min(NULL, 1)", "max('a', 'B')", "min('a', 'B', 'b')",
  "typeof(1)", "typeof(1.0)", "typeof('a')", "typeof(X'')", "typeof(NULL)",
  "zeroblob(3)", "hex(zeroblob(3))", "sqlite_version()", "changes()", "total_changes()", "last_insert_rowid()",
  "0.0 * -1", "-1.0 * 0.0", "1.0 * 0.0", "-(0.0 * 1)",
  "date('2024-01-15')", "date('2024-01-15 12:34:56')", "date('2023-02-29')", "date('2024-02-29')",
  "time('12:34:56')", "time('24:00:00')", "time('23:59:60')", "datetime('2024-01-15 12:34:56.789')",
  "datetime('2024-01-31', '+1 month', 'floor')", "datetime(1709210096, 'unixepoch')",
  "julianday('2024-01-15')", "unixepoch('2024-01-15')", "strftime('%Y-%m-%d %H:%M:%f', '2024-01-15 12:34:56.789')",
  "strftime('%s', '2024-01-15 12:34:56.789', 'subsec')", "strftime('%j', '2024-01-15')",
  "datetime('2024-01-15', 'start of day')", "date('0000-01-01')", "datetime(NULL)", "datetime('bad')",
]

const LEAVES: List[Str] = [
  "NULL", "0", "1", "-1", "2", "3", "7", "-5", "1.5", "-2.5", "0.0",
  "'abc'", "''", "'A'", "'a b'", "X'00ff'", "X''", "TRUE", "FALSE",
]

const BINARY_OPS: List[Str] = [
  "+", "-", "*", "/", "%", "&", "|", "<<", ">>", "||",
  "=", "<>", "<", "<=", ">", ">=", "AND", "OR", "IS", "IS NOT",
]

const UNARY_FUNCS: List[Str] = [
  "abs", "length", "typeof", "hex", "quote", "lower", "upper", "trim", "round",
  "octet_length", "ltrim", "rtrim", "char",
]

const BINARY_FUNCS: List[Str] = ["nullif", "ifnull", "coalesce", "min", "max", "instr", "substr"]

const TERNARY_FUNCS: List[Str] = ["substr", "replace", "iif"]

const CAST_TYPES: List[Str] = ["INTEGER", "REAL", "TEXT", "BLOB", "NUMERIC"]

pure draw_below(state: Int, bound: Int) -> DrawInt {
  let next = state * 1103515245 + 12345
  var reduced = next % 2147483647
  if reduced < 0 { reduced = -reduced }
  DrawInt(value: reduced % bound, state: reduced)
}

pure gen_leaf(state: Int) -> GenOut {
  let draw = draw_below(state, LEAVES.len())
  GenOut(sql: LEAVES[draw.value], state: draw.state)
}

pure gen_expr(state_in: Int, depth: Int) -> GenOut {
  if depth <= 0 { return gen_leaf(state_in) }
  let pick = draw_below(state_in, 12)
  if pick.value <= 1 { return gen_leaf(pick.state) }
  if pick.value <= 4 {
    let left = gen_expr(pick.state, depth - 1)
    let right = gen_expr(left.state, depth - 1)
    let op_draw = draw_below(right.state, BINARY_OPS.len())
    return GenOut(sql: f"({left.sql} {BINARY_OPS[op_draw.value]} {right.sql})", state: op_draw.state)
  }
  if pick.value == 5 {
    let inner = gen_expr(pick.state, depth - 1)
    let form = draw_below(inner.state, 5)
    var sql = ""
    if form.value == 0 {
      sql = f"(NOT ({inner.sql}))"
    } else if form.value == 1 {
      sql = f"(~({inner.sql}))"
    } else if form.value == 2 {
      sql = f"(0 - ({inner.sql}))"
    } else if form.value == 3 {
      sql = f"(({inner.sql}) IS NOT NULL)"
    } else {
      sql = f"(({inner.sql}) IS NULL)"
    }
    return GenOut(sql: sql, state: form.state)
  }
  if pick.value == 6 {
    let inner = gen_expr(pick.state, depth - 1)
    let fn = draw_below(inner.state, UNARY_FUNCS.len())
    return GenOut(sql: f"{UNARY_FUNCS[fn.value]}({inner.sql})", state: fn.state)
  }
  if pick.value == 7 {
    let left = gen_expr(pick.state, depth - 1)
    let right = gen_expr(left.state, depth - 1)
    let fn = draw_below(right.state, BINARY_FUNCS.len())
    return GenOut(sql: f"{BINARY_FUNCS[fn.value]}({left.sql}, {right.sql})", state: fn.state)
  }
  if pick.value == 8 {
    let first = gen_expr(pick.state, depth - 1)
    let second = gen_expr(first.state, depth - 1)
    let third = gen_expr(second.state, depth - 1)
    let fn = draw_below(third.state, TERNARY_FUNCS.len())
    return GenOut(sql: f"{TERNARY_FUNCS[fn.value]}({first.sql}, {second.sql}, {third.sql})", state: fn.state)
  }
  if pick.value == 9 {
    let first = gen_expr(pick.state, depth - 1)
    let second = gen_expr(first.state, depth - 1)
    let third = gen_expr(second.state, depth - 1)
    let choose = draw_below(third.state, 10)
    if choose.value < 4 {
      return GenOut(sql: f"(CASE WHEN ({first.sql}) THEN ({second.sql}) ELSE ({third.sql}) END)", state: choose.state)
    }
    if choose.value < 7 {
      return GenOut(sql: f"(({first.sql}) BETWEEN ({second.sql}) AND ({third.sql}))", state: choose.state)
    }
    if choose.value == 7 {
      return GenOut(sql: f"(({first.sql}) IS NULL)", state: choose.state)
    }
    if choose.value == 8 {
      return GenOut(sql: f"(({first.sql}) IN (1, 'a', NULL))", state: choose.state)
    }
    return GenOut(sql: f"(({first.sql}) LIKE 'a%')", state: choose.state)
  }
  if pick.value == 10 {
    let inner = gen_expr(pick.state, depth - 1)
    let choose = draw_below(inner.state, CAST_TYPES.len())
    return GenOut(sql: f"CAST(({inner.sql}) AS {CAST_TYPES[choose.value]})", state: choose.state)
  }
  let inner = gen_expr(pick.state, depth - 1)
  let form = draw_below(inner.state, 4)
  if form.value == 0 { return GenOut(sql: f"({inner.sql} GLOB 'a*')", state: form.state) }
  if form.value == 1 { return GenOut(sql: f"({inner.sql} LIKE 'a%')", state: form.state) }
  if form.value == 2 { return GenOut(sql: f"({inner.sql} IS NOT NULL)", state: form.state) }
  return GenOut(sql: f"({inner.sql} NOT IN (1, 2))", state: form.state)
}

proc check_expr_batches(handle: ProcessHandle, db: SqliteDb, prefix: Str, exprs: List[Str], batch_size: Int, tally_in: Tally) -> Result[Tally] {
  var tally = tally_in
  var pos = 0
  while pos < exprs.len() {
    let limit = if pos + batch_size < exprs.len() { pos + batch_size } else { exprs.len() }
    let batch = exprs[pos..limit]
    tally = check_expr_query(handle, db, f"{prefix}_{pos}", batch, [], [], tally)?
    pos = limit
  }
  Ok(tally)
}

pure bind_values() -> List[BindValue] {
  return [
  {label: "null", field: "n", oracle: null},
  {label: "zero", field: "i0", oracle: 0},
  {label: "neg", field: "i-42", oracle: -42},
  {label: "min", field: "i-9223372036854775808", oracle: -9223372036854775807 - 1},
  {label: "max", field: "i9223372036854775807", oracle: 9223372036854775807},
  {label: "one_real", field: "f3ff0000000000000", oracle: 1.0},
  {label: "two_half", field: "f4004000000000000", oracle: 2.5},
  {label: "neg_two_half", field: "fc004000000000000", oracle: -2.5},
  {label: "neg_zero", field: "f8000000000000000", oracle: -0.0},
  {label: "text", field: "t616263", oracle: "abc"},
  {label: "empty_text", field: "t", oracle: ""},
  {label: "unicode_text", field: "tc3a9", oracle: "é"},
  {label: "blob", field: "b00ff", oracle: bytes.from_ints([0, 255]) ?? b""},
    {label: "empty_blob", field: "b", oracle: b""},
  ]
}

const BIND_TEMPLATES: List[List[Str]> = [
  ["?1"],
  ["typeof(?1)", "quote(?1)"],
  ["?1 IS NULL", "?1 = ?1", "?1 < 1", "?1 BETWEEN 0 AND 2"],
  ["abs(?1)", "round(?1)", "length(?1)", "octet_length(?1)"],
  ["hex(?1)", "ifnull(?1, 'fallback')", "coalesce(?1, 'fallback')"],
  ["CAST(?1 AS INTEGER)", "CAST(?1 AS REAL)", "CAST(?1 AS TEXT)", "CAST(?1 AS BLOB)"],
  ["substr(?1, 1, 2)", "substr(?1, -2)", "instr(?1, 'b')", "replace(?1, 'a', 'x')"],
  ["min(?1, 2)", "max(?1, 2)", "nullif(?1, 0)", "ifnull(?1, ?1)"],
  ["date(?1)", "typeof(date(?1))"],
  ["?1 || 'x'", "CAST(?1 AS TEXT) || 'x'", "lower(?1)", "upper(?1)"],
]

type PairValues = {label: Str, field1: Str, field2: Str, oracle1: OracleParam, oracle2: OracleParam}

pure pair_values() -> List[PairValues] {
  return [
  {label: "one_one", field1: "i1", field2: "i1", oracle1: 1, oracle2: 1},
  {label: "one_text", field1: "i1", field2: "t31", oracle1: 1, oracle2: "1"},
  {label: "one_real", field1: "i1", field2: "f3ff0000000000000", oracle1: 1, oracle2: 1.0},
  {label: "null_one", field1: "n", field2: "i1", oracle1: null, oracle2: 1},
  {label: "case_text", field1: "t61", field2: "t41", oracle1: "a", oracle2: "A"},
  {label: "blob_pair", field1: "b00ff", field2: "b00ff", oracle1: bytes.from_ints([0, 255]) ?? b"", oracle2: bytes.from_ints([0, 255]) ?? b""},
  {label: "zero_negzero", field1: "i0", field2: "f8000000000000000", oracle1: 0, oracle2: -0.0},
  {label: "negzero_zero", field1: "f8000000000000000", field2: "f0000000000000000", oracle1: -0.0, oracle2: 0.0},
  {label: "text_empty", field1: "t616263", field2: "t", oracle1: "abc", oracle2: ""},
    {label: "empty_blobs", field1: "b", field2: "b", oracle1: b"", oracle2: b""},
  ]
}

const PAIR_EXPRS: List[Str] = [
  "?1", "?2", "?1 = ?2", "?1 IS ?2", "min(?1, ?2)", "max(?1, ?2)", "nullif(?1, ?2)",
]

const UNSUPPORTED_CASES: List[UnsupportedCase] = [
  {sql: "PRAGMA table_list", feature: "PRAGMA table_list"},
  {sql: "SELECT row_number() OVER ()", feature: "window function"},
  {sql: "SELECT json('{}')", feature: "json function"},
  {sql: "WITH x AS (SELECT 1) SELECT 1", feature: "common table expression"},
  {sql: "EXPLAIN SELECT 1", feature: "EXPLAIN"},
  {sql: "ATTACH DATABASE 'x' AS aux", feature: "ATTACH"},
  {sql: "DETACH DATABASE aux", feature: "DETACH"},
  {sql: "VACUUM", feature: "VACUUM"},
  {sql: "ANALYZE", feature: "ANALYZE"},
  {sql: "REINDEX", feature: "REINDEX"},
]

const ERROR_SQL: List[QueryCase] = [
  {label: "no_such_column", sql: "SELECT x"},
  {label: "no_such_function", sql: "SELECT nosuchfunc(1)"},
  {label: "wrong_args", sql: "SELECT abs()"},
  {label: "integer_overflow", sql: "SELECT abs(-9223372036854775808)"},
  {label: "row_value_misused", sql: "SELECT (1, 2)"},
  {label: "incomplete_plus", sql: "SELECT 1 +"},
  {label: "incomplete_from", sql: "SELECT 1 FROM"},
  {label: "incomplete_where", sql: "SELECT 1 WHERE"},
  {label: "incomplete_order", sql: "SELECT 1 ORDER BY"},
]

const PLAIN_QUERIES: List[QueryCase] = [
  {label: "plain_literals", sql: "SELECT 1, 'a', NULL, 2.5, X'00ff'"},
  {label: "where_zero", sql: "SELECT 1, 'a' WHERE 0"},
  {label: "where_one", sql: "SELECT 1, 'a' WHERE 1"},
  {label: "where_null", sql: "SELECT 1, 2 WHERE NULL"},
  {label: "where_compare", sql: "SELECT 1 WHERE 2 > 1"},
  {label: "where_compare_false", sql: "SELECT 1 WHERE 2 < 1"},
  {label: "column_names", sql: "SELECT 1 AS a, 2 AS a, 3, (1), \"a b\", 'q'"},
  {label: "distinct_one", sql: "SELECT DISTINCT 1, 'x'"},
]

proc oracle_cell_text(cell: SqlCell) -> Result[Str] {
  let dynamic: Any = cell
  if dynamic is Str { return Ok(dynamic) }
  fail "expected oracle text cell"
}

proc compare_single_block(tally_in: Tally, label: Str, response: DriverResponse, expected_columns: List[Str], expected_rows: List[List[value.Value]]) -> Tally {
  var tally = tally_in
  if response.errored { return record_mismatch(tally, label, f"driver error [{response.message}]") }
  if response.blocks.len() != 1 { return record_mismatch(tally, label, f"expected one block, got {response.blocks.len()}") }
  let block = response.blocks[0]
  tally = compare_block_columns(tally, f"{label}.columns", block, expected_columns)
  tally = compare_block_rows(tally, f"{label}.rows", block, expected_rows)
  tally = compare_int(tally, f"{label}.changes", 0, block.changes)
  tally = compare_int(tally, f"{label}.last_rowid", 0, block.last_rowid)
  tally
}

proc check_unsupported_case(handle: ProcessHandle, label: Str, item: UnsupportedCase, tally_in: Tally) -> Result[Tally] {
  let response = exec_protocol(handle, "m", item.sql, [])?
  var tally = tally_in
  if !response.errored {
    return Ok(record_mismatch(tally, label, f"driver accepted unsupported statement with {response.blocks.len()} blocks"))
  }
  tally = compare_int(tally, f"{label}.primary", 1, response.primary)
  tally = compare_int(tally, f"{label}.extended", 1, response.extended)
  tally = compare_text(tally, f"{label}.message", "unsupported: " + item.feature, response.message)
  tally = compare_int(tally, f"{label}.blocks", 0, response.blocks.len())
  Ok(tally)
}

proc check_malformed_case(exe: Path, item: MalformedCase, tally_in: Tally) -> Result[Tally] {
  let command = process.command_argv(exe, [exe.display(), DRIVER_ENTRY], stdin: item.input)
  let captured = process.capture(command)?
  let stdout = captured.stdout.utf8()?
  var ends = 0
  for line in stdout.split(separator: "\n") {
    if line == "end" { ends += 1 }
  }
  var tally = tally_in
  let comparisons = tally.comparisons + 1
  if captured.status.ok {
    tally = record_mismatch(Tally(comparisons: comparisons, mismatches: tally.mismatches, details: tally.details), item.label, "driver exited zero on malformed input")
  } else {
    tally = Tally(comparisons: comparisons, mismatches: tally.mismatches, details: tally.details)
  }
  tally = compare_int(tally, f"{item.label}.ends", item.ends, ends)
  Ok(tally)
}

proc malformed_cases() -> Result[List[MalformedCase]] {
  let open_ok = "open\tc\t3a6d656d6f72793a\trwc\n"
  let select_one = bytes.from_text("SELECT 1").hex()
  let select_param = bytes.from_text("SELECT ?").hex()
  let repeated_hex = "61".repeat(524288)?
  let repeated_fields = "\tn".repeat(4094)?
  let repeated_values = "\tn".repeat(2049)?
  let long_name = "c".repeat(65)?
  let nul_byte = bytes.from_ints([0])?
  var many_connections = ""
  var index = 0
  while index < 33 {
    many_connections += f"open\tc{index}\t3a6d656d6f72793a\trwc\n"
    index += 1
  }
  let items: List[MalformedCase] = [
    MalformedCase(label: "unknown_op", input: bytes.from_text("bogus\tx\n"), ends: 0),
    MalformedCase(label: "open_missing_fields", input: bytes.from_text("open\tc\t3a6d656d6f72793a\n"), ends: 0),
    MalformedCase(label: "open_extra_field", input: bytes.from_text("open\tc\t3a6d656d6f72793a\trwc\textra\n"), ends: 0),
    MalformedCase(label: "close_missing_fields", input: bytes.from_text("close\n"), ends: 0),
    MalformedCase(label: "close_extra_field", input: bytes.from_text("close\tc\textra\n"), ends: 0),
    MalformedCase(label: "exec_missing_sql", input: bytes.from_text("exec\tc\n"), ends: 0),
    MalformedCase(label: "invalid_mode", input: bytes.from_text("open\tc\t3a6d656d6f72793a\tbad\n"), ends: 0),
    MalformedCase(label: "odd_path_hex", input: bytes.from_text("open\tc\t3a6d656d6f72793\trwc\n"), ends: 0),
    MalformedCase(label: "uppercase_path_hex", input: bytes.from_text("open\tc\t3A6D656D6F72793A\trwc\n"), ends: 0),
    MalformedCase(label: "empty_path", input: bytes.from_text("open\tc\t\trwc\n"), ends: 0),
    MalformedCase(label: "nul_path", input: bytes.from_text("open\tc\t610062\trwc\n"), ends: 0),
    MalformedCase(label: "invalid_conn_name_space", input: bytes.from_text("open\ta b\t3a6d656d6f72793a\trwc\n"), ends: 0),
    MalformedCase(label: "invalid_conn_name_long", input: bytes.from_text("open\t" + long_name + "\t3a6d656d6f72793a\trwc\n"), ends: 0),
    MalformedCase(label: "duplicate_open", input: bytes.from_text(open_ok + open_ok), ends: 1),
    MalformedCase(label: "unknown_conn_exec", input: bytes.from_text("exec\tc\t" + select_one + "\n"), ends: 0),
    MalformedCase(label: "unknown_conn_close", input: bytes.from_text("close\tc\n"), ends: 0),
    MalformedCase(label: "empty_line", input: bytes.from_text("\n"), ends: 0),
    MalformedCase(label: "carriage_return", input: bytes.from_text("open\tc\t3a6d656d6f72793a\trwc\r\n"), ends: 0),
    MalformedCase(label: "unterminated_line", input: bytes.from_text("open\tc\t3a6d656d6f72793a\trwc"), ends: 0),
    MalformedCase(label: "embedded_nul", input: bytes.concat([bytes.from_text("open\tc\t3a6d656d6f72793a\trwc"), nul_byte, bytes.from_text("\n")]), ends: 0),
    MalformedCase(label: "malformed_value", input: bytes.from_text(open_ok + "exec\tc\t" + select_param + "\tzz\n"), ends: 1),
    MalformedCase(label: "int_overflow_value", input: bytes.from_text(open_ok + "exec\tc\t" + select_param + "\ti9223372036854775808\n"), ends: 1),
    MalformedCase(label: "odd_value_hex", input: bytes.from_text(open_ok + "exec\tc\t" + select_param + "\tt6\n"), ends: 1),
    MalformedCase(label: "uppercase_value_hex", input: bytes.from_text(open_ok + "exec\tc\t" + select_param + "\tt6A\n"), ends: 1),
    MalformedCase(label: "binding_count_missing", input: bytes.from_text(open_ok + "exec\tc\t" + select_param + "\n"), ends: 1),
    MalformedCase(label: "binding_count_extra", input: bytes.from_text(open_ok + "exec\tc\t" + select_one + "\tn\n"), ends: 1),
    MalformedCase(label: "binding_count_empty_sql", input: bytes.from_text(open_ok + "exec\tc\t\tn\n"), ends: 1),
    MalformedCase(label: "too_many_fields", input: bytes.from_text("exec\tc\t" + select_one + repeated_fields + "\n"), ends: 0),
    MalformedCase(label: "too_many_values", input: bytes.from_text(open_ok + "exec\tc\t" + select_one + repeated_values + "\n"), ends: 1),
    MalformedCase(label: "overlong_line", input: bytes.from_text("exec\tc\t" + repeated_hex + "\n"), ends: 0),
    MalformedCase(label: "too_many_connections", input: bytes.from_text(many_connections), ends: 32),
    MalformedCase(label: "valid_then_malformed", input: bytes.from_text(open_ok + "bogus\n"), ends: 1),
    MalformedCase(label: "valid_then_binding_mismatch", input: bytes.from_text(open_ok + "exec\tc\t" + select_param + "\n"), ends: 1),
    MalformedCase(label: "valid_then_unknown_close", input: bytes.from_text(open_ok + "close\tz\n"), ends: 1),
    MalformedCase(label: "valid_then_unknown_exec", input: bytes.from_text(open_ok + "exec\tz\t" + select_one + "\n"), ends: 1),
  ]
  Ok(items)
}

proc main() {
  let db = sqlite.memory()?
  let version_result = db.query("SELECT sqlite_version()", [])?
  let version_text = oracle_cell_text(version_result.rows[0][0])?
  print f"sqlite_version={version_text}"
  assert version_text == "3.54.1", "SQLite 3.54.1 is the protocol oracle"
  let exe = driver_exe()?
  let handle = spawn_driver()?
  var tally = zero_tally()

  let opened_main = open_protocol(handle, "m", "3a6d656d6f72793a", "rwc")?
  tally = compare_int(tally, "open_main.errored", 0, if opened_main.errored { 1 } else { 0 })
  tally = compare_int(tally, "open_main.blocks", 0, opened_main.blocks.len())

  let canary = exec_protocol(handle, "m", "SELECT 7 + 8", [])?
  tally = compare_single_block(tally, "canary", canary, ["7 + 8"], [[value.SqlInt(15)]])

  let scratch_dir = p".work/tmp"
  scratch_dir.mkdir() ?? { |_| () }
  let file_path = p".work/tmp/protocol_file.db"
  file_path.unlink() ?? { |_| () }
  let missing_open = open_protocol(handle, "missing", bytes.from_text(".work/tmp/protocol_missing.db").hex(), "ro")?
  tally = compare_int(tally, "file_open.missing.errored", 1, if missing_open.errored { 1 } else { 0 })
  tally = compare_int(tally, "file_open.missing.primary", 14, missing_open.primary)
  tally = compare_int(tally, "file_open.missing.extended", 14, missing_open.extended)
  tally = compare_text(tally, "file_open.missing.message", "unable to open database file", missing_open.message)

  let file_open = open_protocol(handle, "f", bytes.from_text(".work/tmp/protocol_file.db").hex(), "rwc")?
  tally = compare_int(tally, "file_open.errored", 0, if file_open.errored { 1 } else { 0 })
  tally = compare_int(tally, "file_open.blocks", 0, file_open.blocks.len())
  let file_create = exec_protocol(handle, "f", "CREATE TABLE t(a INTEGER); INSERT INTO t VALUES(7)", [])?
  tally = compare_int(tally, "file_open.create.errored", 0, if file_create.errored { 1 } else { 0 })
  let file_select = exec_protocol(handle, "f", "SELECT a FROM t", [])?
  tally = compare_int(tally, "file_open.select.errored", 0, if file_select.errored { 1 } else { 0 })
  tally = compare_int(tally, "file_open.select.blocks", 1, file_select.blocks.len())
  if file_select.blocks.len() == 1 {
    let block = file_select.blocks[0]
    tally = compare_block_columns(tally, "file_open.select.columns", block, ["a"])
    tally = compare_block_rows(tally, "file_open.select.rows", block, [[value.SqlInt(7)]])
    tally = compare_int(tally, "file_open.select.changes", 1, block.changes)
    tally = compare_int(tally, "file_open.select.last_rowid", 1, block.last_rowid)
  }
  let file_close = close_protocol(handle, "f")?
  tally = compare_int(tally, "file_open.close.errored", 0, if file_close.errored { 1 } else { 0 })
  let file_reopen = open_protocol(handle, "f", bytes.from_text(".work/tmp/protocol_file.db").hex(), "ro")?
  tally = compare_int(tally, "file_open.reopen.errored", 0, if file_reopen.errored { 1 } else { 0 })
  let file_select_ro = exec_protocol(handle, "f", "SELECT a FROM t", [])?
  tally = compare_single_block(tally, "file_open.reopen.select", file_select_ro, ["a"], [[value.SqlInt(7)]])
  let file_write_ro = exec_protocol(handle, "f", "INSERT INTO t VALUES(8)", [])?
  tally = compare_int(tally, "file_open.readonly.errored", 1, if file_write_ro.errored { 1 } else { 0 })
  tally = compare_text(tally, "file_open.readonly.message", "attempt to write a readonly database", file_write_ro.message)
  let file_close_ro = close_protocol(handle, "f")?
  tally = compare_int(tally, "file_open.close_ro.errored", 0, if file_close_ro.errored { 1 } else { 0 })
  file_path.unlink() ?? { |_| () }

  let open_a = open_protocol(handle, "a", "3a6d656d6f72793a", "rwc")?
  let open_b = open_protocol(handle, "b", "3a6d656d6f72793a", "rwc")?
  tally = compare_int(tally, "connections.open_a", 0, if open_a.errored { 1 } else { 0 })
  tally = compare_int(tally, "connections.open_b", 0, if open_b.errored { 1 } else { 0 })
  let value_a = exec_protocol(handle, "a", "SELECT 1", [])?
  tally = compare_single_block(tally, "connections.value_a", value_a, ["1"], [[value.SqlInt(1)]])
  let value_b = exec_protocol(handle, "b", "SELECT 2", [])?
  tally = compare_single_block(tally, "connections.value_b", value_b, ["2"], [[value.SqlInt(2)]])
  let closed_a = close_protocol(handle, "a")?
  tally = compare_int(tally, "connections.close_a", 0, if closed_a.errored { 1 } else { 0 })
  let reopen_a = open_protocol(handle, "a", "3a6d656d6f72793a", "ro")?
  tally = compare_int(tally, "connections.reopen_a", 0, if reopen_a.errored { 1 } else { 0 })
  let closed_a2 = close_protocol(handle, "a")?
  let closed_b = close_protocol(handle, "b")?
  tally = compare_int(tally, "connections.close_a2", 0, if closed_a2.errored { 1 } else { 0 })
  tally = compare_int(tally, "connections.close_b", 0, if closed_b.errored { 1 } else { 0 })

  tally = check_expr_batches(handle, db, "curated", CURATED_EXPRS, 4, tally)?

  var seed_state = SEED
  var random_exprs: List[Str] = []
  var random_index = 0
  while random_index < 600 {
    let depth = if random_index % 3 == 0 { 3 } else { 2 }
    let generated = gen_expr(seed_state, depth)
    seed_state = generated.state
    random_exprs += [generated.sql]
    random_index += 1
  }
  tally = check_expr_batches(handle, db, "random", random_exprs, 4, tally)?

  let bind_list = bind_values()
  var bind_index = 0
  for value_case in bind_list {
    var template_index = 0
    for exprs in BIND_TEMPLATES {
      tally = check_expr_query(handle, db, f"bind_{bind_index}_{template_index}", exprs, [value_case.field], [value_case.oracle], tally)?
      template_index += 1
    }
    bind_index += 1
  }

  for pair in pair_values() {
    tally = check_expr_query(handle, db, f"pair_{pair.label}", PAIR_EXPRS, [pair.field1, pair.field2], [pair.oracle1, pair.oracle2], tally)?
  }

  let gap_response = exec_protocol(handle, "m", "SELECT ?2", ["n", "i5"])?
  tally = compare_single_block(tally, "binding_gap", gap_response, ["?2"], [[value.SqlInt(5)]])

  let anon_response = exec_protocol(handle, "m", "SELECT ?, ?", ["i3", "t61"])?
  let anon_oracle = oracle_query(db, "SELECT ?, ?", [3, "a"])
  if anon_oracle.ok and anon_oracle.rows.len() == 1 {
    let anon_expected_0 = cell_to_value(anon_oracle.rows[0][0])?
    let anon_expected_1 = cell_to_value(anon_oracle.rows[0][1])?
    tally = compare_single_block(tally, "binding_anonymous", anon_response, ["?", "?"], [[anon_expected_0, anon_expected_1]])
  } else {
    tally = record_mismatch(tally, "binding_anonymous", "oracle query failed")
  }

  let multi = exec_protocol(handle, "m", "SELECT 1, 'a'; SELECT 2 AS b", [])?
  tally = compare_int(tally, "multi.errored", 0, if multi.errored { 1 } else { 0 })
  tally = compare_int(tally, "multi.blocks", 2, multi.blocks.len())
  if multi.blocks.len() == 2 {
    tally = compare_block_columns(tally, "multi.first.columns", multi.blocks[0], ["1", "'a'"])
    tally = compare_block_rows(tally, "multi.first.rows", multi.blocks[0], [[value.SqlInt(1), value.SqlText(bytes.from_text("a"))]])
    tally = compare_block_columns(tally, "multi.second.columns", multi.blocks[1], ["b"])
    tally = compare_block_rows(tally, "multi.second.rows", multi.blocks[1], [[value.SqlInt(2)]])
  }

  let multi_bind = exec_protocol(handle, "m", "SELECT ?; SELECT ?", ["i7"])?
  tally = compare_int(tally, "multi_bind.errored", 0, if multi_bind.errored { 1 } else { 0 })
  tally = compare_int(tally, "multi_bind.blocks", 2, multi_bind.blocks.len())
  if multi_bind.blocks.len() == 2 {
    tally = compare_block_rows(tally, "multi_bind.first.rows", multi_bind.blocks[0], [[value.SqlInt(7)]])
    tally = compare_block_rows(tally, "multi_bind.second.rows", multi_bind.blocks[1], [[value.SqlNull]])
  }

  var unsupported_index = 0
  for item in UNSUPPORTED_CASES {
    tally = check_unsupported_case(handle, f"unsupported_{unsupported_index}", item, tally)?
    unsupported_index += 1
  }

  let partial = exec_protocol(handle, "m", "SELECT 1; PRAGMA table_list; SELECT 2", [])?
  tally = compare_int(tally, "partial.blocks", 1, partial.blocks.len())
  tally = compare_int(tally, "partial.errored", 1, if partial.errored { 1 } else { 0 })
  tally = compare_text(tally, "partial.message", "unsupported: PRAGMA table_list", partial.message)
  if partial.blocks.len() == 1 {
    tally = compare_block_rows(tally, "partial.first.rows", partial.blocks[0], [[value.SqlInt(1)]])
  }

  for item in ERROR_SQL {
    tally = check_error_sql(handle, db, f"error_{item.label}", item.sql, tally)?
  }

  for item in PLAIN_QUERIES {
    tally = check_plain_query(handle, db, f"plain_{item.label}", item.sql, tally)?
  }

  let posinf_bits = bytes.from_ints([127, 240, 0, 0, 0, 0, 0, 0])?
  let neginf_bits = bytes.from_ints([255, 240, 0, 0, 0, 0, 0, 0])?
  let posinf = bytes.unpack_float(posinf_bits, offset: 0, format: "binary64", endian: "big")?
  let neginf = bytes.unpack_float(neginf_bits, offset: 0, format: "binary64", endian: "big")?
  let typed_fields = ["n", "i-9223372036854775808", "i9223372036854775807", "f8000000000000000", "f7ff0000000000000", "ffff0000000000000"]
  let typed_expected: List[value.Value] = [value.SqlNull, value.SqlInt(-9223372036854775807 - 1), value.SqlInt(9223372036854775807), value.SqlReal(-0.0), value.SqlReal(posinf), value.SqlReal(neginf)]
  let typed_response = exec_protocol(handle, "m", "SELECT ?1, ?2, ?3, ?4, ?5, ?6", typed_fields)?
  tally = compare_single_block(tally, "typed_scalars", typed_response, ["?1", "?2", "?3", "?4", "?5", "?6"], [typed_expected])

  let nan_response = exec_protocol(handle, "m", "SELECT typeof(?1), ?1", ["f7ff8000000000000"])?
  tally = compare_single_block(tally, "binding_nan", nan_response, ["typeof(?1)", "?1"], [[value.SqlText(bytes.from_text("null")), value.SqlNull]])

  let text_fields = ["t610062", "t", "b", "b00ff", "t8081", "n"]
  let text_expected: List[value.Value] = [
    value.SqlText(bytes.from_ints([97, 0, 98])?),
    value.SqlText(b""),
    value.SqlBlob(b""),
    value.SqlBlob(bytes.from_ints([0, 255])?),
    value.SqlText(bytes.from_ints([128, 129])?),
    value.SqlNull,
  ]
  let text_response = exec_protocol(handle, "m", "SELECT ?1, ?2, ?3, ?4, ?5, ?6", text_fields)?
  tally = compare_single_block(tally, "typed_text_blob", text_response, ["?1", "?2", "?3", "?4", "?5", "?6"], [text_expected])

  let float_expr_response = exec_protocol(handle, "m", "SELECT 0.0 / 0.0, -1.0 * 0.0, 1e999, -1e999", [])?
  tally = compare_single_block(tally, "typed_float_expressions", float_expr_response, ["0.0 / 0.0", "-1.0 * 0.0", "1e999", "-1e999"], [[value.SqlNull, value.SqlReal(-0.0), value.SqlReal(posinf), value.SqlReal(neginf)]])

  let invalid_text_response = exec_protocol(handle, "m", "SELECT typeof(?1), hex(CAST(?1 AS BLOB)), octet_length(?1)", ["t8081"])?
  tally = compare_single_block(tally, "binding_invalid_utf8_text", invalid_text_response, ["typeof(?1)", "hex(CAST(?1 AS BLOB))", "octet_length(?1)"], [[value.SqlText(bytes.from_text("text")), value.SqlText(bytes.from_text("8081")), value.SqlInt(2)]])

  let nul_text_response = exec_protocol(handle, "m", "SELECT typeof(?1), hex(CAST(?1 AS BLOB)), octet_length(?1)", ["t610062"])?
  tally = compare_single_block(tally, "binding_embedded_nul_text", nul_text_response, ["typeof(?1)", "hex(CAST(?1 AS BLOB))", "octet_length(?1)"], [[value.SqlText(bytes.from_text("text")), value.SqlText(bytes.from_text("610062")), value.SqlInt(3)]])

  tally = check_plain_query(handle, db, "randomblob_shape", "SELECT typeof(randomblob(5)), length(randomblob(7)), typeof(randomblob(0)), length(randomblob(0))", tally)?

  let empty_sql = exec_protocol(handle, "m", "", [])?
  tally = compare_int(tally, "empty_sql.errored", 0, if empty_sql.errored { 1 } else { 0 })
  tally = compare_int(tally, "empty_sql.blocks", 0, empty_sql.blocks.len())
  let semicolon_sql = exec_protocol(handle, "m", "; ; -- note\n", [])?
  tally = compare_int(tally, "semicolon_sql.errored", 0, if semicolon_sql.errored { 1 } else { 0 })
  tally = compare_int(tally, "semicolon_sql.blocks", 0, semicolon_sql.blocks.len())

  for item in malformed_cases()? {
    tally = check_malformed_case(exe, item, tally)?
  }

  let negative = compare_values(zero_tally(), "negative_control", value.SqlInt(2), value.SqlInt(1))
  print f"negative_control: comparisons={negative.comparisons} mismatches={negative.mismatches}"
  if negative.comparisons == 0 or negative.mismatches == 0 {
    print "PROTOCOL FAILED: negative control was not caught"
    exit 1
  }

  let closed_main = close_protocol(handle, "m")?
  tally = compare_int(tally, "close_main.errored", 0, if closed_main.errored { 1 } else { 0 })
  tally = compare_int(tally, "close_main.blocks", 0, closed_main.blocks.len())
  let _ = handle.close_stdin()
  let trailing = read_line(handle)?
  tally = compare_int(tally, "trailing_output", 0, if trailing == null { 0 } else { 1 })
  let waited = wait handle
  match waited {
    Ok(status) => {
      let ok_value = if status.ok { 1 } else { 0 }
      tally = compare_int(tally, "driver_exit_ok", 1, ok_value)
    },
    Err(error) => {
      tally = record_mismatch(tally, "driver_exit", error.message)
    }
  }

  print f"comparisons={tally.comparisons} mismatches={tally.mismatches}"
  if tally.comparisons == 0 {
    print "PROTOCOL FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    for detail in tally.details {
      print f"mismatch: {detail}"
    }
    print "PROTOCOL FAILED"
    exit 1
  }
  print "PROTOCOL PASSED"
  exit 0
}
