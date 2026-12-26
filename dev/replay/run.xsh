##! Replay runner for dev/inventory/replay and private replay directories: runs every SQL script through the pinned SQLite oracle adapter and the native engine driver over the typed adapter protocol, compares every statement result and the reopened final table contents, reports pass, divergent or unsupported per script by feature class, runs negative controls on the comparator and on the qualification gate, and exits nonzero according to the selected mode.
##!
##! Usage: xsh dev/replay/run.xsh [--permissive|--strict] [REPLAY_DIR]
##! The positional argument is a replay script directory; the default is dev/inventory/replay. Text cells replace each side's own scratch database path with <db>, because the two drivers run on two distinct files by construction, so PRAGMA database_list reports one comparable file column.
##!
##! Scripts that read the wall clock ('now', current_timestamp, current_time or current_date) have every oracle/native statement pair aligned to a fresh wall-clock second so both drivers observe the same time. An attempt that straddles a second boundary and diverges is rerun from fresh databases, up to three attempts. The SQL and the comparison are unchanged.
##!
##! Modes:
##! - permissive (the default, also selected with --permissive): reports diagnostics for every script and exits nonzero only on a divergent or crashed script, a failed comparator negative control, or infrastructure failure. Unsupported, missing and partially executed scripts are reported without gating.
##! - strict (--strict, the qualification gate): every script must run every statement and compare equal, so any unsupported feature class, missing expected script, empty script, partially executed script (compared fewer statements than it has), divergent script, crashed script, or failed negative control fails with nonzero. The default replay directory's expected public scripts are boxes.sql, laputa.sql, stats.sql and tinysentry.sql; a private directory expects at least one script and every script it holds must pass.

use applet
use bytes
use fs
use path
use process
use time

const MAX_LINE = 1048576
const DRIVER_LIFETIME = 900s
const CLOCK_ATTEMPTS = 3
const CLOCK_ALIGN_MS = 120
const ORACLE_EXE = ".work/oracle/adapter"
const NATIVE_ENTRY = "src/cli/main.xsh"
const SCRATCH_DIR = ".work/tmp/replay"
const DEFAULT_REPLAY_DIR = "dev/inventory/replay"
const PUBLIC_SCRIPTS: List[Str] = ["boxes.sql", "laputa.sql", "stats.sql", "tinysentry.sql"]

const TK_SEMI = 0
const TK_WS = 1
const TK_OTHER = 2
const TK_EXPLAIN = 3
const TK_CREATE = 4
const TK_TEMP = 5
const TK_TRIGGER = 6
const TK_END = 7

type Block = {columns: List[Str], rows: List[List[Str]], changes: Int, last_rowid: Int}
type Response = {
  blocks: List[Block],
  errored: Bool,
  primary: Int,
  extended: Int,
  message_hex: Str,
  partial_columns: List[Str],
  partial_rows: List[List[Str]]
}
type CompareOutcome = {equal: Bool, detail: Str, rows: Int, unordered_used: Bool}
type FinalizeResult = {divergences: List[Str], tables: Int, rows: Int}
enum Outcome { OutcomePass, OutcomeDivergent, OutcomeUnsupported, OutcomeCrashed }
enum ReplayMode { ModePermissive, ModeStrict }
type StrictFinding = {category: Str, detail: Str}
type GateVerdict = {strict_ok: Bool, permissive_ok: Bool, findings: List[StrictFinding], diagnostic_lines: List[Str]}
type ScriptResult = {
  name: Str,
  outcome: Outcome,
  statements: Int,
  compared: Int,
  unsupported_statements: Int,
  rows_compared: Int,
  tables_compared: Int,
  table_rows_compared: Int,
  unsupported: List[Str],
  details: List[Str]
}
type NegativeOutcome = {ok: Bool, detail: Str}
type ScriptAttempt = {result: ScriptResult, retry: Bool}

proc one_line(text: Str) -> Str {
  text.replace("\n", with: " ").replace("\t", with: " ")
}

proc is_space_byte(byte: Int) -> Bool {
  byte == 32 or byte == 9 or byte == 10 or byte == 13 or byte == 12
}

proc is_ident_byte(byte: Int) -> Bool {
  (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or byte == 95 or byte == 36 or byte >= 128
}

proc ascii_lower(text: Str) -> Str {
  var out: List[Int] = []
  for index in range(text.byte_len()) {
    let byte = text.byte_at(index) ?? 0
    if byte >= 65 and byte <= 90 {
      out += [byte + 32]
    } else {
      out += [byte]
    }
  }
  match bytes.from_ints(out) {
    Ok(data) => data.decode_lossy(),
    Err(_) => text
  }
}

pure transition(state: Int, token: Int) -> Int {
  if token == TK_WS { return state }
  if state == 0 or state == 1 {
    if token == TK_SEMI { return 1 }
    if token == TK_EXPLAIN { return 3 }
    if token == TK_CREATE { return 4 }
    return 2
  }
  if state == 2 {
    if token == TK_SEMI { return 1 }
    return 2
  }
  if state == 3 {
    if token == TK_SEMI { return 1 }
    if token == TK_CREATE { return 4 }
    if token == TK_OTHER { return 3 }
    return 2
  }
  if state == 4 {
    if token == TK_SEMI { return 1 }
    if token == TK_TEMP { return 4 }
    if token == TK_TRIGGER { return 5 }
    return 2
  }
  if state == 5 {
    if token == TK_SEMI { return 6 }
    return 5
  }
  if state == 6 {
    if token == TK_SEMI { return 6 }
    if token == TK_END { return 7 }
    return 5
  }
  if token == TK_SEMI { return 1 }
  return 5
}

proc skip_line_comment(text: Str, start: Int) -> Int {
  var index = start + 2
  let length = text.byte_len()
  while index < length and (text.byte_at(index) ?? 0) != 10 {
    index += 1
  }
  index
}

proc skip_block_comment(text: Str, start: Int) -> Int {
  var index = start + 2
  let length = text.byte_len()
  while index + 1 < length {
    if (text.byte_at(index) ?? 0) == 42 and (text.byte_at(index + 1) ?? 0) == 47 {
      return index + 2
    }
    index += 1
  }
  length
}

proc skip_quoted(text: Str, start: Int, quote: Int) -> Int {
  var index = start + 1
  let length = text.byte_len()
  while index < length {
    let byte = text.byte_at(index) ?? 0
    if byte == quote {
      if index + 1 < length and (text.byte_at(index + 1) ?? -1) == quote {
        index += 2
      } else {
        return index + 1
      }
    } else {
      index += 1
    }
  }
  length
}

proc skip_bracket(text: Str, start: Int) -> Int {
  var index = start + 1
  let length = text.byte_len()
  while index < length and (text.byte_at(index) ?? 0) != 93 {
    index += 1
  }
  if index < length { index + 1 } else { length }
}

proc keyword_token(text: Str, start: Int, end: Int) -> Int {
  let word = ascii_lower(text.byte_slice(offset: start, length: end - start))
  if word == "create" { return TK_CREATE }
  if word == "temp" or word == "temporary" { return TK_TEMP }
  if word == "trigger" { return TK_TRIGGER }
  if word == "end" { return TK_END }
  if word == "explain" { return TK_EXPLAIN }
  TK_OTHER
}

proc split_statements(text: Str) -> List[Str] {
  var statements: List[Str] = []
  let length = text.byte_len()
  var index = 0
  var start = 0
  var state = 0
  var has_code = false
  while index < length {
    let byte = text.byte_at(index) ?? 0
    if is_space_byte(byte) {
      index += 1
      continue
    }
    if byte == 45 and index + 1 < length and (text.byte_at(index + 1) ?? 0) == 45 {
      index = skip_line_comment(text, index)
      continue
    }
    if byte == 47 and index + 1 < length and (text.byte_at(index + 1) ?? 0) == 42 {
      index = skip_block_comment(text, index)
      continue
    }
    if byte == 39 or byte == 34 or byte == 96 {
      index = skip_quoted(text, index, byte)
      state = transition(state, TK_OTHER)
      has_code = true
      continue
    }
    if byte == 91 {
      index = skip_bracket(text, index)
      state = transition(state, TK_OTHER)
      has_code = true
      continue
    }
    if byte == 59 {
      index += 1
      state = transition(state, TK_SEMI)
      if state == 1 {
        if has_code {
          let statement = text.byte_slice(offset: start, length: index - start).trim()
          if statement.byte_len() > 0 {
            statements += [statement]
          }
        }
        start = index
        has_code = false
      }
      continue
    }
    if is_ident_byte(byte) {
      var end = index
      while end < length and is_ident_byte(text.byte_at(end) ?? 0) {
        end += 1
      }
      state = transition(state, keyword_token(text, index, end))
      has_code = true
      index = end
      continue
    }
    state = transition(state, TK_OTHER)
    has_code = true
    index += 1
  }
  if start < length and has_code {
    let statement = text.byte_slice(offset: start, length: length - start).trim()
    if statement.byte_len() > 0 {
      statements += [statement]
    }
  }
  statements
}

proc first_keyword(sql: Str) -> Str {
  var index = 0
  let length = sql.byte_len()
  while index < length {
    let byte = sql.byte_at(index) ?? 0
    if is_space_byte(byte) {
      index += 1
      continue
    }
    if byte == 45 and index + 1 < length and (sql.byte_at(index + 1) ?? 0) == 45 {
      index = skip_line_comment(sql, index)
      continue
    }
    if byte == 47 and index + 1 < length and (sql.byte_at(index + 1) ?? 0) == 42 {
      index = skip_block_comment(sql, index)
      continue
    }
    if is_ident_byte(byte) {
      var end = index
      while end < length and is_ident_byte(sql.byte_at(end) ?? 0) {
        end += 1
      }
      return ascii_lower(sql.byte_slice(offset: index, length: end - index))
    }
    return ""
  }
  ""
}

proc has_top_level_order_by(sql: Str) -> Bool {
  var index = 0
  let length = sql.byte_len()
  var depth = 0
  var previous_order = false
  while index < length {
    let byte = sql.byte_at(index) ?? 0
    if is_space_byte(byte) {
      index += 1
      continue
    }
    if byte == 45 and index + 1 < length and (sql.byte_at(index + 1) ?? 0) == 45 {
      index = skip_line_comment(sql, index)
      continue
    }
    if byte == 47 and index + 1 < length and (sql.byte_at(index + 1) ?? 0) == 42 {
      index = skip_block_comment(sql, index)
      continue
    }
    if byte == 39 or byte == 34 or byte == 96 {
      index = skip_quoted(sql, index, byte)
      previous_order = false
      continue
    }
    if byte == 91 {
      index = skip_bracket(sql, index)
      previous_order = false
      continue
    }
    if byte == 40 {
      depth += 1
      previous_order = false
      index += 1
      continue
    }
    if byte == 41 {
      if depth > 0 { depth -= 1 }
      previous_order = false
      index += 1
      continue
    }
    if is_ident_byte(byte) {
      var end = index
      while end < length and is_ident_byte(sql.byte_at(end) ?? 0) {
        end += 1
      }
      if depth == 0 {
        let word = ascii_lower(sql.byte_slice(offset: index, length: end - index))
        if previous_order and word == "by" { return true }
        previous_order = word == "order"
      } else {
        previous_order = false
      }
      index = end
      continue
    }
    previous_order = false
    index += 1
  }
  false
}

proc unordered_allowed(sql: Str) -> Bool {
  let first = first_keyword(sql)
  if first != "select" and first != "with" { return false }
  !has_top_level_order_by(sql)
}

proc hex_nibble(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { return byte - 48 }
  if byte >= 97 and byte <= 102 { return byte - 87 }
  -1
}

proc hex_to_bytes(hex: Str) -> Result[Bytes] {
  if hex.byte_len() % 2 != 0 { fail "odd hex length" }
  var out: List[Int] = []
  var index = 0
  while index < hex.byte_len() {
    let high = hex_nibble(hex.byte_at(index) ?? -1)
    let low = hex_nibble(hex.byte_at(index + 1) ?? -1)
    if high < 0 or low < 0 { fail "invalid hex digit" }
    out += [high * 16 + low]
    index += 2
  }
  bytes.from_ints(out)?
}

proc message_text(message_hex: Str) -> Str {
  match hex_to_bytes(message_hex) {
    Ok(data) => data.decode_lossy(),
    Err(_) => "<malformed message>"
  }
}

proc parse_int_field(text: Str) -> Result[Int] {
  match text.parse_int() {
    Ok(value) => Ok(value),
    Err(_) => fail f"driver integer field is malformed: {text}"
  }
}

proc read_driver_line(handle: ProcessHandle) -> Result[Str?] {
  let raw = handle.read_stdout_line(max_bytes: MAX_LINE)?
  if raw == null { return Ok(null) }
  let text = (raw ?? b"").utf8()?
  Ok(text)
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

proc read_response(handle: ProcessHandle) -> Result[Response] {
  var blocks: List[Block] = []
  var current_columns: List[Str] = []
  var current_rows: List[List[Str]] = []
  var in_block = false
  var errored = false
  var primary = 0
  var extended = 0
  var message_hex = ""
  var partial_columns: List[Str] = []
  var partial_rows: List[List[Str]] = []
  loop {
    let maybe = read_driver_line(handle)?
    if maybe == null { fail "driver closed output before end" }
    let line = maybe ?? ""
    if line == "end" {
      if in_block { fail "driver ended result block without done" }
      return Ok(Response(blocks: blocks, errored: errored, primary: primary, extended: extended,
        message_hex: message_hex, partial_columns: partial_columns, partial_rows: partial_rows))
    }
    let fields = line.split(separator: "\t")
    if fields.len() == 0 { fail "empty driver line" }
    let tag = fields[0]
    if tag == "cols" {
      if in_block or errored { fail "driver columns out of order" }
      current_columns = fields[1..]
      current_rows = []
      in_block = true
    } else if tag == "row" {
      if !in_block or errored { fail "driver row outside result block" }
      let cells = fields[1..]
      if cells.len() != current_columns.len() { fail "driver row width mismatch" }
      current_rows += [cells]
    } else if tag == "done" {
      if !in_block or errored or fields.len() != 3 { fail "malformed driver done line" }
      let changes = parse_int_field(fields[1])?
      let last_rowid = parse_int_field(fields[2])?
      blocks += [Block(columns: current_columns, rows: current_rows, changes: changes, last_rowid: last_rowid)]
      in_block = false
      current_columns = []
      current_rows = []
    } else if tag == "err" {
      if fields.len() != 4 { fail "malformed driver err line" }
      primary = parse_int_field(fields[1])?
      extended = parse_int_field(fields[2])?
      message_hex = fields[3]
      errored = true
      if in_block {
        partial_columns = current_columns
        partial_rows = current_rows
      }
      in_block = false
      current_columns = []
      current_rows = []
    } else {
      fail f"unknown driver line: {one_line(line)}"
    }
  }
  fail "unreachable"
}

proc send_exec(handle: ProcessHandle, conn: Str, sql: Str) -> Result[Response] {
  send_line(handle, f"exec\t{conn}\t{bytes.from_text(sql).hex()}")?
  read_response(handle)
}

proc send_open(handle: ProcessHandle, conn: Str, db_path: Path, mode: Str) -> Result[Response] {
  send_line(handle, f"open\t{conn}\t{bytes.from_text(db_path.display()).hex()}\t{mode}")?
  read_response(handle)
}

proc send_close(handle: ProcessHandle, conn: Str) -> Result[Response] {
  send_line(handle, f"close\t{conn}")?
  read_response(handle)
}

proc rows_to_keys(rows: List[List[Str]]) -> List[Str] {
  var keys: List[Str] = []
  for row in rows {
    keys += [row.join("\t")]
  }
  keys
}

proc rows_detail(oracle_rows: List[List[Str]], engine_rows: List[List[Str]]) -> Str {
  if oracle_rows.len() != engine_rows.len() {
    return f"row count oracle {oracle_rows.len()} engine {engine_rows.len()}"
  }
  var index = 0
  while index < oracle_rows.len() {
    let left = oracle_rows[index].join(",")
    let right = engine_rows[index].join(",")
    if left != right {
      return f"row {index}: oracle [{left}] engine [{right}]"
    }
    index += 1
  }
  "rows differ"
}

proc compare_rows(oracle_rows: List[List[Str]], engine_rows: List[List[Str]], allow_unordered: Bool) -> CompareOutcome {
  if oracle_rows.len() != engine_rows.len() {
    return CompareOutcome(equal: false, detail: rows_detail(oracle_rows, engine_rows), rows: if oracle_rows.len() > engine_rows.len() { oracle_rows.len() } else { engine_rows.len() }, unordered_used: false)
  }
  let oracle_keys = rows_to_keys(oracle_rows)
  let engine_keys = rows_to_keys(engine_rows)
  if oracle_keys == engine_keys {
    return CompareOutcome(equal: true, detail: "", rows: oracle_rows.len(), unordered_used: false)
  }
  if allow_unordered {
    let sorted_oracle = oracle_keys |> sort()
    let sorted_engine = engine_keys |> sort()
    if sorted_oracle == sorted_engine {
      return CompareOutcome(equal: true, detail: "", rows: oracle_rows.len(), unordered_used: true)
    }
  }
  CompareOutcome(equal: false, detail: rows_detail(oracle_rows, engine_rows), rows: oracle_rows.len(), unordered_used: false)
}

proc compare_responses(oracle: Response, engine: Response, allow_unordered: Bool) -> CompareOutcome {
  if oracle.errored != engine.errored {
    let left = if oracle.errored {
      f"oracle error {oracle.primary}/{oracle.extended} [{message_text(oracle.message_hex)}]"
    } else {
      "oracle success"
    }
    let right = if engine.errored {
      f"engine error {engine.primary}/{engine.extended} [{message_text(engine.message_hex)}]"
    } else {
      "engine success"
    }
    return CompareOutcome(equal: false, detail: f"{left} vs {right}", rows: 0, unordered_used: false)
  }
  if oracle.errored {
    if oracle.primary != engine.primary or oracle.extended != engine.extended {
      return CompareOutcome(equal: false, detail: f"error codes oracle {oracle.primary}/{oracle.extended} engine {engine.primary}/{engine.extended}", rows: 0, unordered_used: false)
    }
    if oracle.message_hex != engine.message_hex {
      return CompareOutcome(equal: false, detail: f"error message oracle [{message_text(oracle.message_hex)}] engine [{message_text(engine.message_hex)}]", rows: 0, unordered_used: false)
    }
    if oracle.partial_columns.join(",") != engine.partial_columns.join(",") {
      return CompareOutcome(equal: false, detail: f"partial columns oracle [{oracle.partial_columns.join(",")}] engine [{engine.partial_columns.join(",")}]", rows: 0, unordered_used: false)
    }
    let partial = compare_rows(oracle.partial_rows, engine.partial_rows, false)
    if !partial.equal {
      return CompareOutcome(equal: false, detail: f"partial {partial.detail}", rows: partial.rows, unordered_used: false)
    }
    return CompareOutcome(equal: true, detail: "", rows: partial.rows, unordered_used: false)
  }
  if oracle.partial_columns.join(",") != engine.partial_columns.join(",") or oracle.partial_rows.len() != engine.partial_rows.len() {
    return CompareOutcome(equal: false, detail: "unexpected partial result block", rows: 0, unordered_used: false)
  }
  if oracle.blocks.len() != engine.blocks.len() {
    return CompareOutcome(equal: false, detail: f"result block count oracle {oracle.blocks.len()} engine {engine.blocks.len()}", rows: 0, unordered_used: false)
  }
  var rows_total = 0
  var unordered_used = false
  var index = 0
  while index < oracle.blocks.len() {
    let left = oracle.blocks[index]
    let right = engine.blocks[index]
    if left.columns.join(",") != right.columns.join(",") {
      return CompareOutcome(equal: false, detail: f"block {index} columns oracle [{left.columns.join(",")}] engine [{right.columns.join(",")}]", rows: rows_total, unordered_used: unordered_used)
    }
    if left.changes != right.changes or left.last_rowid != right.last_rowid {
      return CompareOutcome(equal: false, detail: f"block {index} done oracle {left.changes}/{left.last_rowid} engine {right.changes}/{right.last_rowid}", rows: rows_total, unordered_used: unordered_used)
    }
    let rows_outcome = compare_rows(left.rows, right.rows, allow_unordered)
    rows_total += rows_outcome.rows
    if rows_outcome.unordered_used { unordered_used = true }
    if !rows_outcome.equal {
      return CompareOutcome(equal: false, detail: f"block {index} {rows_outcome.detail}", rows: rows_total, unordered_used: unordered_used)
    }
    index += 1
  }
  CompareOutcome(equal: true, detail: "", rows: rows_total, unordered_used: unordered_used)
}

proc normalize_cell(cell: Str, path_hex: Str) -> Str {
  if path_hex.byte_len() == 0 { return cell }
  if cell.byte_len() == 0 or (cell.byte_at(0) ?? 0) != 116 { return cell }
  let hex = cell.byte_slice(offset: 1, length: cell.byte_len() - 1)
  if hex.find(path_hex) == null { return cell }
  var out = "t"
  var index = 0
  while index < hex.byte_len() {
    let found = hex.find(path_hex, index)
    if found == null {
      out = out + hex.byte_slice(offset: index, length: hex.byte_len() - index)
      index = hex.byte_len()
    } else {
      let at = found ?? index
      out = out + hex.byte_slice(offset: index, length: at - index) + "3c64623e"
      index = at + path_hex.byte_len()
    }
  }
  out
}

proc normalize_rows(rows: List[List[Str]], path_hex: Str) -> List[List[Str]] {
  var out: List[List[Str]] = []
  for row in rows {
    var cells: List[Str] = []
    for cell in row {
      cells += [normalize_cell(cell, path_hex)]
    }
    out += [cells]
  }
  out
}

proc normalize_response(response: Response, db_path: Path) -> Response {
  let path_hex = bytes.from_text(db_path.display()).hex()
  var blocks: List[Block] = []
  for block in response.blocks {
    blocks += [Block(columns: block.columns, rows: normalize_rows(block.rows, path_hex), changes: block.changes, last_rowid: block.last_rowid)]
  }
  Response(blocks: blocks, errored: response.errored, primary: response.primary, extended: response.extended,
    message_hex: response.message_hex, partial_columns: response.partial_columns,
    partial_rows: normalize_rows(response.partial_rows, path_hex))
}

proc unsupported_feature(response: Response) -> Str? {
  if !response.errored { return null }
  let message = message_text(response.message_hex)
  let prefix = "unsupported: "
  if !message.starts_with(prefix) { return null }
  let rest = message.byte_slice(offset: prefix.byte_len()).trim()
  if rest.byte_len() == 0 {
    let fallback: Str? = message
    return fallback
  }
  let found: Str? = rest
  found
}

proc remove_quiet(path: Path) {
  let _ = path.remove()
}

proc reset_db(db_path: Path) {
  let base = db_path.display()
  remove_quiet(db_path)
  remove_quiet(fp"{base}-journal")
  remove_quiet(fp"{base}-wal")
  remove_quiet(fp"{base}-shm")
}

proc sanitize_name(name: Str) -> Str {
  var out: List[Int] = []
  for index in range(name.byte_len()) {
    let byte = name.byte_at(index) ?? 0
    let safe = (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or byte == 46 or byte == 45 or byte == 95
    if safe {
      out += [byte]
    } else {
      out += [95]
    }
  }
  match bytes.from_ints(out) {
    Ok(data) => data.decode_lossy(),
    Err(_) => "script"
  }
}

proc close_quiet(handle: ProcessHandle, conn: Str) {
  let sent = send_line(handle, f"close\t{conn}")
  match sent {
    Ok(_) => {
      let _ = read_response(handle)
    },
    Err(_) => {}
  }
}

proc shutdown_quiet(handle: ProcessHandle) {
  let _ = handle.close_stdin()
  let waited = wait handle
  match waited {
    Ok(_) => {},
    Err(_) => {
      let _ = handle.cancel(signal: "TERM", kill_after: 100ms)
    }
  }
}

proc stop_driver(handle: ProcessHandle, label: Str) -> Result[Unit] {
  handle.close_stdin()?
  let trailing = read_driver_line(handle)?
  if trailing != null {
    fail f"{label} driver printed output after close"
  }
  let status = wait handle?
  if !status.ok {
    fail f"{label} driver exited with status {status.exit_code() ?? -1}"
  }
  Ok(())
}

proc ensure_clean_response(response: Response, what: Str) -> Result[Unit] {
  if response.errored {
    fail f"{what} failed: {response.primary}/{response.extended} [{message_text(response.message_hex)}]"
  }
  Ok(())
}

proc decode_table_names(response: Response) -> Result[List[Str]] {
  var names: List[Str] = []
  for block in response.blocks {
    for row in block.rows {
      if row.len() != 1 { fail "table list row has wrong width" }
      let cell = row[0]
      if cell.byte_len() == 0 or (cell.byte_at(0) ?? 0) != 116 { fail "table list cell is not text" }
      let data = hex_to_bytes(cell.byte_slice(offset: 1))?
      let name = data.utf8()?
      names += [name]
    }
  }
  names
}

proc finalize_tables(oracle_handle: ProcessHandle, engine_handle: ProcessHandle, oracle_db: Path, engine_db: Path) -> Result[FinalizeResult] {
  var divergences: List[Str] = []
  let oracle_close = send_close(oracle_handle, "main")?
  ensure_clean_response(oracle_close, "oracle close")?
  let engine_close = send_close(engine_handle, "main")?
  if engine_close.errored {
    divergences += [f"close: engine error {engine_close.primary}/{engine_close.extended} [{message_text(engine_close.message_hex)}]"]
    return Ok(FinalizeResult(divergences: divergences, tables: 0, rows: 0))
  }
  let oracle_open = send_open(oracle_handle, "main", oracle_db, "ro")?
  ensure_clean_response(oracle_open, "oracle reopen")?
  let engine_open = send_open(engine_handle, "main", engine_db, "ro")?
  if engine_open.errored {
    divergences += [f"reopen: engine error {engine_open.primary}/{engine_open.extended} [{message_text(engine_open.message_hex)}]"]
    close_quiet(oracle_handle, "main")
    return Ok(FinalizeResult(divergences: divergences, tables: 0, rows: 0))
  }
  let list_sql = "SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name"
  let oracle_list = send_exec(oracle_handle, "main", list_sql)?
  ensure_clean_response(oracle_list, "oracle table list")?
  let engine_list = send_exec(engine_handle, "main", list_sql)?
  if engine_list.errored {
    divergences += [f"table list: engine error {engine_list.primary}/{engine_list.extended} [{message_text(engine_list.message_hex)}]"]
    close_quiet(oracle_handle, "main")
    close_quiet(engine_handle, "main")
    return Ok(FinalizeResult(divergences: divergences, tables: 0, rows: 0))
  }
  let list_compare = compare_responses(oracle_list, engine_list, false)
  if !list_compare.equal {
    divergences += [f"table list: {list_compare.detail}"]
    close_quiet(oracle_handle, "main")
    close_quiet(engine_handle, "main")
    return Ok(FinalizeResult(divergences: divergences, tables: 0, rows: 0))
  }
  let names = decode_table_names(oracle_list)?
  var tables = 0
  var rows_total = 0
  for name in names {
    let quoted = "\"" + name.replace("\"", with: "\"\"") + "\""
    let sql = "SELECT * FROM " + quoted
    let oracle_dump = send_exec(oracle_handle, "main", sql)?
    ensure_clean_response(oracle_dump, "oracle dump " + name)?
    let engine_dump = send_exec(engine_handle, "main", sql)?
    let dump_compare = compare_responses(oracle_dump, engine_dump, true)
    tables += 1
    rows_total += dump_compare.rows
    if !dump_compare.equal {
      divergences += [f"table {name}: {dump_compare.detail}"]
    }
  }
  let oracle_close_final = send_close(oracle_handle, "main")?
  ensure_clean_response(oracle_close_final, "oracle final close")?
  let engine_close_final = send_close(engine_handle, "main")?
  ensure_clean_response(engine_close_final, "engine final close")?
  Ok(FinalizeResult(divergences: divergences, tables: tables, rows: rows_total))
}

proc clock_sensitive_text(text: Str) -> Bool {
  let lowered = ascii_lower(text)
  lowered.find("'now'") != null or lowered.find("current_timestamp") != null or lowered.find("current_time") != null or lowered.find("current_date") != null
}

proc align_to_second() -> Result[Unit] {
  var tries = 0
  while tries < 4 {
    let offset = time.now() % 1000
    if offset <= CLOCK_ALIGN_MS {
      return Ok(())
    }
    time.sleep(time.millis(1000 - offset + 2))?
    tries += 1
  }
  Ok(())
}

proc run_script(name: Str, text: Str, workdir: Path, root: Path, oracle_exe: Path, xsh_exe: Path, native_entry: Path) -> Result[ScriptResult] {
  let sensitive = clock_sensitive_text(text)
  let attempts = if sensitive { CLOCK_ATTEMPTS } else { 1 }
  var last = ScriptResult(name: name, outcome: OutcomeCrashed, statements: 0, compared: 0,
    unsupported_statements: 0, rows_compared: 0, tables_compared: 0, table_rows_compared: 0,
    unsupported: [], details: [])
  for attempt in range(attempts) {
    let outcome = run_script_attempt(name, text, workdir, root, oracle_exe, xsh_exe, native_entry, sensitive)?
    last = outcome.result
    if !outcome.retry { break }
  }
  Ok(last)
}

proc run_script_attempt(name: Str, text: Str, workdir: Path, root: Path, oracle_exe: Path, xsh_exe: Path, native_entry: Path, sensitive: Bool) -> Result[ScriptAttempt] {
  let statements = split_statements(text)
  if statements.len() == 0 { fail f"{name}: script contains no statements" }
  let safe = sanitize_name(name)
  let oracle_db = workdir / (safe + ".oracle.db")
  let engine_db = workdir / (safe + ".engine.db")
  reset_db(oracle_db)
  reset_db(engine_db)
  let oracle_command = process.command_argv(oracle_exe, [oracle_exe.display()], cwd: root)
  let native_command = process.command_argv(xsh_exe, [xsh_exe.display(), native_entry.display()], cwd: root)
  let oracle_handle = process.spawn_duplex(oracle_command, DRIVER_LIFETIME)?
  let engine_spawn = process.spawn_duplex(native_command, DRIVER_LIFETIME)
  let engine_handle = match engine_spawn {
    Ok(handle) => handle,
    Err(error) => {
      shutdown_quiet(oracle_handle)
      fail f"cannot start engine driver: {error.message}"
    }
  }
  let oracle_open = send_open(oracle_handle, "main", oracle_db, "rwc")?
  ensure_clean_response(oracle_open, "oracle open")?
  let engine_open = send_open(engine_handle, "main", engine_db, "rwc")?
  ensure_clean_response(engine_open, "engine open")?
  var unsupported_features: List[Str] = []
  var seen_features: Map[Bool] = {}
  var divergences: List[Str] = []
  var compared = 0
  var unsupported_statements = 0
  var rows_compared = 0
  var tables_compared = 0
  var table_rows_compared = 0
  var index = 0
  var stopped_early = false
  var crossed = false
  while index < statements.len() {
    let sql = statements[index]
    if sensitive {
      align_to_second()?
    }
    let before_second = if sensitive { time.now() / 1000 } else { 0 }
    let oracle_response = normalize_response(send_exec(oracle_handle, "main", sql)?, oracle_db)
    let engine_result = send_exec(engine_handle, "main", sql)
    let after_second = if sensitive { time.now() / 1000 } else { 0 }
    if sensitive and before_second != after_second {
      crossed = true
    }
    match engine_result {
      Err(error) => {
        if unsupported_features.len() > 0 or divergences.len() > 0 {
          stopped_early = true
          break
        }
        return Err(error)
      },
      Ok(raw_engine_response) => {
        let engine_response = normalize_response(raw_engine_response, engine_db)
        let feature = unsupported_feature(engine_response)
        if feature != null {
          let feature_name = feature ?? ""
          if !(feature_name in seen_features) {
            seen_features[feature_name] = true
            unsupported_features += [feature_name]
          }
          unsupported_statements += 1
        } else if unsupported_features.len() == 0 {
          let outcome = compare_responses(oracle_response, engine_response, unordered_allowed(sql))
          compared += 1
          rows_compared += outcome.rows
          if !outcome.equal {
            divergences += [f"statement {index + 1}: {outcome.detail} | sql: {one_line(sql)}"]
          }
        }
      }
    }
    index += 1
  }
  if unsupported_features.len() == 0 and divergences.len() == 0 and !stopped_early {
    let finalized = finalize_tables(oracle_handle, engine_handle, oracle_db, engine_db)?
    tables_compared = finalized.tables
    table_rows_compared = finalized.rows
    for item in finalized.divergences {
      divergences += [item]
    }
    stop_driver(oracle_handle, "oracle")?
    stop_driver(engine_handle, "engine")?
  } else {
    close_quiet(oracle_handle, "main")
    close_quiet(engine_handle, "main")
    shutdown_quiet(oracle_handle)
    shutdown_quiet(engine_handle)
  }
  let outcome: Outcome = if divergences.len() > 0 {
    OutcomeDivergent
  } else if unsupported_features.len() > 0 {
    OutcomeUnsupported
  } else if stopped_early {
    OutcomeCrashed
  } else {
    OutcomePass
  }
  let details = if divergences.len() > 10 { divergences[..10] } else { divergences }
  Ok(ScriptAttempt(retry: sensitive and crossed and divergences.len() > 0,
    result: ScriptResult(name: name, outcome: outcome, statements: statements.len(), compared: compared,
      unsupported_statements: unsupported_statements, rows_compared: rows_compared,
      tables_compared: tables_compared, table_rows_compared: table_rows_compared,
      unsupported: unsupported_features, details: details)))
}

proc list_scripts(dir: Path) -> Result[List[Str]] {
  let entries = fs.children(dir)?.collect()
  var names: List[Str] = []
  for entry in entries {
    if entry.kind == "file" and entry.name.ends_with(".sql") {
      names += [entry.name]
    }
  }
  Ok(names |> sort())
}

proc negative_control() -> NegativeOutcome {
  let oracle = Response(
    blocks: [Block(columns: ["61"], rows: [["i1"]], changes: 0, last_rowid: 0)],
    errored: false, primary: 0, extended: 0, message_hex: "", partial_columns: [], partial_rows: []
  )
  let same = Response(
    blocks: [Block(columns: ["61"], rows: [["i1"]], changes: 0, last_rowid: 0)],
    errored: false, primary: 0, extended: 0, message_hex: "", partial_columns: [], partial_rows: []
  )
  let wrong_type = Response(
    blocks: [Block(columns: ["61"], rows: [["t31"]], changes: 0, last_rowid: 0)],
    errored: false, primary: 0, extended: 0, message_hex: "", partial_columns: [], partial_rows: []
  )
  let wrong_error = Response(
    blocks: [], errored: true, primary: 19, extended: 1299, message_hex: bytes.from_text("NOT NULL constraint failed").hex(),
    partial_columns: [], partial_rows: []
  )
  let plain = compare_responses(oracle, same, false)
  if !plain.equal {
    return NegativeOutcome(ok: false, detail: "identical responses were reported different")
  }
  let mismatched = compare_responses(oracle, wrong_type, false)
  if mismatched.equal {
    return NegativeOutcome(ok: false, detail: "typed cell mismatch was not caught")
  }
  let error_side = compare_responses(oracle, wrong_error, false)
  if error_side.equal {
    return NegativeOutcome(ok: false, detail: "error versus success was not caught")
  }
  let reversed_oracle = Response(
    blocks: [Block(columns: ["61"], rows: [["i1"], ["i2"]], changes: 0, last_rowid: 0)],
    errored: false, primary: 0, extended: 0, message_hex: "", partial_columns: [], partial_rows: []
  )
  let reversed_engine = Response(
    blocks: [Block(columns: ["61"], rows: [["i2"], ["i1"]], changes: 0, last_rowid: 0)],
    errored: false, primary: 0, extended: 0, message_hex: "", partial_columns: [], partial_rows: []
  )
  let ordered = compare_responses(reversed_oracle, reversed_engine, false)
  if ordered.equal {
    return NegativeOutcome(ok: false, detail: "reordered ordered rows were not caught")
  }
  let unordered = compare_responses(reversed_oracle, reversed_engine, true)
  if !unordered.equal {
    return NegativeOutcome(ok: false, detail: "unordered rows were reported different")
  }
  let unsupported_response = Response(
    blocks: [], errored: true, primary: 1, extended: 1,
    message_hex: bytes.from_text("unsupported: synthetic class").hex(),
    partial_columns: [], partial_rows: []
  )
  let classified = unsupported_feature(unsupported_response)
  let expected_feature = "synthetic class"
  if classified == null {
    return NegativeOutcome(ok: false, detail: "unsupported message class was not recognized")
  }
  let classified_text = classified ?? ""
  if classified_text != expected_feature {
    return NegativeOutcome(ok: false, detail: f"unsupported message class was {classified_text}")
  }
  let ordinary_error = Response(
    blocks: [], errored: true, primary: 1, extended: 1,
    message_hex: bytes.from_text("no such table: missing").hex(),
    partial_columns: [], partial_rows: []
  )
  if unsupported_feature(ordinary_error) != null {
    return NegativeOutcome(ok: false, detail: "ordinary SQL error was classified unsupported")
  }
  NegativeOutcome(ok: true, detail: "typed cell, error, ordering and unsupported class mismatches caught")
}

type RunAll = {results: List[ScriptResult], missing: List[Str]}
type ModeArgs = {mode: ReplayMode, rest: List[Str]}

proc missing_scripts(names: List[Str], expected: List[Str]) -> List[Str] {
  var absent: List[Str] = []
  for want in expected {
    var present = false
    for name in names {
      if name == want { present = true }
    }
    if !present { absent += [want] }
  }
  absent
}

proc run_all(arguments: List[Str]) -> Result[RunAll] {
  if arguments.len() > 1 { fail "usage: run.xsh [--permissive|--strict] [REPLAY_DIR]" }
  let script = path.absolute(process.script_path()?)?
  let root = script.parent().parent().parent()
  let oracle_exe = root / ORACLE_EXE
  let native_entry = root / NATIVE_ENTRY
  if !(oracle_exe.exists() ?? false) { fail f"missing oracle adapter {oracle_exe.display()}; run make oracle" }
  if !(native_entry.exists() ?? false) { fail f"missing native driver {native_entry.display()}" }
  let xsh_exe = applet.current_exe()?
  let is_default = arguments.len() == 0
  let replay_dir = if is_default {
    root / DEFAULT_REPLAY_DIR
  } else {
    path.absolute(fp"{arguments[0]}")?
  }
  if !(replay_dir.is_dir() ?? false) { fail f"not a replay directory: {replay_dir.display()}" }
  let workdir = root / SCRATCH_DIR
  workdir.mkdir()?
  let names = list_scripts(replay_dir)?
  if names.len() == 0 { fail f"no replay scripts in {replay_dir.display()}" }
  let expected = if is_default { PUBLIC_SCRIPTS } else { [] }
  var results: List[ScriptResult] = []
  for name in names {
    let script_path = replay_dir / name
    let text = match script_path.read_text() {
      Ok(data) => data,
      Err(error) => {
        results += [ScriptResult(name: name, outcome: OutcomeCrashed, statements: 0, compared: 0,
          unsupported_statements: 0, rows_compared: 0, tables_compared: 0, table_rows_compared: 0,
          unsupported: [], details: [f"cannot read script: {one_line(error.message)}"])]
        continue
      }
    }
    match run_script(name, text, workdir, root, oracle_exe, xsh_exe, native_entry) {
      Ok(result) => { results += [result] },
      Err(error) => {
        results += [ScriptResult(name: name, outcome: OutcomeCrashed, statements: 0, compared: 0,
          unsupported_statements: 0, rows_compared: 0, tables_compared: 0, table_rows_compared: 0,
          unsupported: [], details: [one_line(error.message)])]
      }
    }
  }
  Ok(RunAll(results: results, missing: missing_scripts(names, expected)))
}

proc diagnostic_lines(results: List[ScriptResult], missing: List[Str]) -> List[Str] {
  var lines: List[Str] = []
  var passes = 0
  var divergent = 0
  var unsupported = 0
  var crashed = 0
  var comparisons = 0
  var feature_counts: Map[Int] = {}
  for result in results {
    match result.outcome {
      OutcomePass => { passes += 1 },
      OutcomeDivergent => { divergent += 1 },
      OutcomeUnsupported => { unsupported += 1 },
      OutcomeCrashed => { crashed += 1 },
    }
    comparisons += result.compared
    for feature in result.unsupported {
      feature_counts[feature] = (feature_counts.get(feature) ?? 0) + 1
    }
  }
  lines += [f"replay: scripts={results.len()} pass={passes} divergent={divergent} unsupported={unsupported} crashed={crashed} comparisons={comparisons} missing={missing.len()}"]
  for result in results {
    let features = if result.unsupported.len() > 0 { result.unsupported.join(",") } else { "-" }
    lines += [f"replay script\t{result.name}\t{outcome_text(result.outcome)}\tstatements={result.statements}\tcompared={result.compared}\tunsupported={result.unsupported_statements}\ttables={result.tables_compared}\trows={result.rows_compared + result.table_rows_compared}\tfeatures={features}"]
    for detail in result.details {
      lines += [f"replay detail\t{result.name}\t{detail}"]
    }
  }
  for name in missing {
    lines += [f"replay missing\t{name}"]
  }
  for {key, value} in feature_counts {
    lines += [f"replay unsupported-class\t{key}\tscripts={value}"]
  }
  lines
}

proc strict_findings(results: List[ScriptResult], missing: List[Str]) -> List[StrictFinding] {
  var out: List[StrictFinding] = []
  for name in missing {
    out += [StrictFinding(category: "missing", detail: f"expected script {name} is absent from the replay directory")]
  }
  for result in results {
    if result.statements == 0 {
      out += [StrictFinding(category: "missing", detail: f"script {result.name} has no statements")]
    }
    if result.unsupported.len() > 0 or result.unsupported_statements > 0 {
      let features = result.unsupported.join(",")
      out += [StrictFinding(category: "unsupported", detail: f"script {result.name} stopped at unsupported classes [{features}] statements={result.unsupported_statements}")]
    }
    if result.statements > 0 and result.compared < result.statements {
      out += [StrictFinding(category: "partial", detail: f"script {result.name} compared {result.compared} of {result.statements} statements")]
    }
    match result.outcome {
      OutcomeDivergent => {
        let first = if result.details.len() > 0 { result.details[0] } else { "results differ" }
        out += [StrictFinding(category: "divergent", detail: f"script {result.name} diverged: {first}")]
      },
      OutcomeCrashed => {
        let first = if result.details.len() > 0 { result.details[0] } else { "driver closed output before end" }
        out += [StrictFinding(category: "crashed", detail: f"script {result.name} crashed: {first}")]
      },
      else => {},
    }
  }
  out
}

proc evaluate_gate(results: List[ScriptResult], missing: List[Str], negative: NegativeOutcome) -> GateVerdict {
  let findings = strict_findings(results, missing)
  var divergent = false
  var crashed = false
  for result in results {
    match result.outcome {
      OutcomeDivergent => { divergent = true },
      OutcomeCrashed => { crashed = true },
      else => {},
    }
  }
  let permissive_ok = !divergent and !crashed and negative.ok
  GateVerdict(strict_ok: findings.len() == 0 and negative.ok, permissive_ok: permissive_ok, findings: findings, diagnostic_lines: diagnostic_lines(results, missing))
}

proc report(results: List[ScriptResult], missing: List[Str], negative: NegativeOutcome, mode: ReplayMode) -> Bool {
  let verdict = evaluate_gate(results, missing, negative)
  for line in verdict.diagnostic_lines {
    print f"{line}"
  }
  if negative.ok {
    print f"replay negative-control\tcaught\t{negative.detail}"
  } else {
    print f"replay negative-control\tFAILED\t{negative.detail}"
  }
  match mode {
    ModeStrict => {
      for finding in verdict.findings {
        print f"replay strict\t{finding.category}\t{finding.detail}"
      }
      if verdict.strict_ok {
        print "replay strict: PASS"
      } else {
        print "replay strict: FAILED"
      }
      verdict.strict_ok
    },
    ModePermissive => {
      if verdict.permissive_ok {
        print "replay: PASS"
      } else {
        print "replay: FAILED"
      }
      verdict.permissive_ok
    },
  }
}

proc gate_negative_control() -> NegativeOutcome {
  let negative = NegativeOutcome(ok: true, detail: "synthetic")
  let unsupported_result = ScriptResult(name: "unsupported.sql", outcome: OutcomeUnsupported, statements: 3, compared: 2,
    unsupported_statements: 1, rows_compared: 1, tables_compared: 0, table_rows_compared: 0,
    unsupported: ["synthetic class"], details: [])
  let missing_result: List[ScriptResult] = []
  let partial_result = ScriptResult(name: "partial.sql", outcome: OutcomePass, statements: 4, compared: 3,
    unsupported_statements: 0, rows_compared: 2, tables_compared: 1, table_rows_compared: 1,
    unsupported: [], details: [])
  let divergent_result = ScriptResult(name: "divergent.sql", outcome: OutcomeDivergent, statements: 2, compared: 2,
    unsupported_statements: 0, rows_compared: 1, tables_compared: 0, table_rows_compared: 0,
    unsupported: [], details: ["statement 1: row 0 differs"])
  let crashed_result = ScriptResult(name: "crashed.sql", outcome: OutcomeCrashed, statements: 2, compared: 0,
    unsupported_statements: 0, rows_compared: 0, tables_compared: 0, table_rows_compared: 0,
    unsupported: [], details: ["driver closed output before end"])
  let clean_result = ScriptResult(name: "clean.sql", outcome: OutcomePass, statements: 2, compared: 2,
    unsupported_statements: 0, rows_compared: 2, tables_compared: 1, table_rows_compared: 1,
    unsupported: [], details: [])

  let clean_gate = evaluate_gate([clean_result], [], negative)
  if !clean_gate.strict_ok or !clean_gate.permissive_ok {
    return NegativeOutcome(ok: false, detail: "clean replay failed the gate")
  }
  var cases: List[List[ScriptResult]> = [[unsupported_result], missing_result, [partial_result], [divergent_result], [crashed_result]]
  var missing_lists: List[List[Str]] = [[], ["absent.sql"], [], [], []]
  var categories: List[Str] = ["unsupported", "missing", "partial", "divergent", "crashed"]
  var expect_permissive: List[Bool] = [true, true, true, false, false]
  var index = 0
  while index < cases.len() {
    let verdict = evaluate_gate(cases[index], missing_lists[index], negative)
    let want = categories[index]
    if verdict.strict_ok {
      return NegativeOutcome(ok: false, detail: f"strict gate accepted a {want} replay")
    }
    var found_category = false
    for finding in verdict.findings {
      if finding.category == want { found_category = true }
    }
    if !found_category {
      return NegativeOutcome(ok: false, detail: f"strict gate did not classify a {want} replay")
    }
    if verdict.permissive_ok != expect_permissive[index] {
      return NegativeOutcome(ok: false, detail: f"permissive gate result for a {want} replay was {verdict.permissive_ok}")
    }
    var has_diagnostic = false
    for line in verdict.diagnostic_lines {
      if line.starts_with("replay script") or line.starts_with("replay missing") {
        has_diagnostic = true
      }
    }
    if !has_diagnostic {
      return NegativeOutcome(ok: false, detail: f"permissive diagnostics missing for a {want} replay")
    }
    index += 1
  }
  NegativeOutcome(ok: true, detail: "unsupported, missing, partial, divergent and crashed replays fail strict and report diagnostics permissively")
}

proc outcome_text(value: Outcome) -> Str {
  match value {
    OutcomePass => "pass",
    OutcomeDivergent => "divergent",
    OutcomeUnsupported => "unsupported",
    OutcomeCrashed => "crashed",
  }
}

proc parse_mode(arguments: List[Str]) -> Result[ModeArgs] {
  var mode = ModePermissive
  var rest: List[Str] = []
  for item in arguments {
    if item == "--strict" {
      mode = ModeStrict
    } else if item == "--permissive" {
      mode = ModePermissive
    } else if item.starts_with("--") {
      fail f"unknown option {item}"
    } else {
      rest += [item]
    }
  }
  Ok(ModeArgs(mode: mode, rest: rest))
}

proc run_main(arguments: List[Str]) -> Result[Int] {
  let parsed = parse_mode(arguments)?
  let ran = run_all(parsed.rest)?
  let negative = negative_control()
  let gate_control = gate_negative_control()
  let combined = NegativeOutcome(ok: negative.ok and gate_control.ok, detail: f"comparator: {negative.detail}; gate: {gate_control.detail}")
  let ok = report(ran.results, ran.missing, combined, parsed.mode)
  Ok(if ok { 0 } else { 1 })
}

let exit_code = match run_main(args) {
  Ok(code) => code,
  Err(error) => {
    eprint f"replay: {one_line(error.message)}"
    1
  }
}
exit exit_code
