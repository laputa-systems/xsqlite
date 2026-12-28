##! Driver regression scenario: drives src/cli/main.xsh over the adapter protocol and compares
##! every result with SQLite 3.54.1. It builds the corpus delete shape in miniature (tab0 plus
##! tab1..tab4 with plain, multi-column DESC, UNIQUE and single DESC indexes, bulk INSERT..SELECT
##! copies, DELETE col3 <= cut and the NOT query), and a DISTINCT over a 32x32 join that holds
##! more rows than the old driver sort_rows limit of 1000. The first argument overrides the row
##! count (default 120; 10000 reproduces the corpus file's table sizes on a quiet host).

use process
use sqlite
use src.contracts.value

const DRIVER_ENTRY = "src/cli/main.xsh"
const DEFAULT_ROWS = 120
const CHUNK = 500
const COL3_CUT = 78747

type QueryResponse = {errored: Bool, message: Str, rows: List[List[Str]]}

proc driver_exe() -> Result[Path] {
  match applet.current_exe() {
    Ok(path) => Ok(path),
    Err(_) => Ok(p".work/tools/xsh"),
  }
}

proc corpus_schema(name: Str) -> List[Str] {
  [
    f"CREATE TABLE {name}(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)",
  ]
}

proc tab0_inserts(rows: Int) -> List[Str] {
  var out: List[Str] = []
  var start = 0
  while start < rows {
    var end = start + CHUNK
    if end > rows { end = rows }
    var parts: List[Str] = []
    var i = start
    while i < end {
      if i > start { parts += [","] }
      let c0 = (i * 41) % 100000
      let c3 = (i * 7919) % 100000
      parts += [f"({i},{c0},{i} * 1.25,'t{i}',{c3},{i} * 0.5,'u{i}')"]
      i += 1
    }
    out += ["INSERT INTO tab0 VALUES" + parts.join("")]
    start = end
  }
  out
}

proc setup_statements(rows: Int) -> List[Str] {
  var out: List[Str] = ["CREATE TABLE tab0(pk INTEGER PRIMARY KEY, col0 INTEGER, col1 FLOAT, col2 TEXT, col3 INTEGER, col4 FLOAT, col5 TEXT)"]
  for sql in tab0_inserts(rows) { out += [sql] }
  out += corpus_schema("tab1")
  out += ["CREATE INDEX idx_tab1_0 ON tab1 (col0)"]
  out += ["CREATE INDEX idx_tab1_1 ON tab1 (col1)"]
  out += ["CREATE INDEX idx_tab1_3 ON tab1 (col3)"]
  out += ["CREATE INDEX idx_tab1_4 ON tab1 (col4)"]
  out += ["INSERT INTO tab1 SELECT * FROM tab0"]
  out += corpus_schema("tab2")
  out += ["CREATE INDEX idx_tab2_2 ON tab2 (col1,col4 DESC)"]
  out += ["CREATE UNIQUE INDEX idx_tab2_3 ON tab2 (col4)"]
  out += ["INSERT INTO tab2 SELECT * FROM tab0"]
  out += corpus_schema("tab3")
  out += ["CREATE INDEX idx_tab3_0 ON tab3 (col3 DESC)"]
  out += ["CREATE INDEX idx_tab3_3 ON tab3 (col1 DESC)"]
  out += ["INSERT INTO tab3 SELECT * FROM tab0"]
  out += corpus_schema("tab4")
  out += ["CREATE UNIQUE INDEX idx_tab4_0 ON tab4 (col4 DESC)"]
  out += ["CREATE INDEX idx_tab4_5 ON tab4 (col0)"]
  out += ["INSERT INTO tab4 SELECT * FROM tab0"]
  out
}

proc case_statements() -> List[Str] {
  var out: List[Str] = []
  for name in ["tab0", "tab1", "tab2", "tab3", "tab4"] {
    out += [f"DELETE FROM {name} WHERE col3 <= {COL3_CUT}"]
    out += [f"SELECT count(*) FROM {name} WHERE col3 <= {COL3_CUT}"]
    out += [f"SELECT pk FROM {name} WHERE NOT (col3 <= {COL3_CUT})"]
    out += [f"UPDATE {name} SET col3 = col3 + 1, col0 = col0 + 1 WHERE col3 > {COL3_CUT}"]
    out += [f"SELECT count(*), sum(col3) FROM {name}"]
    out += [f"DELETE FROM {name} WHERE pk < 10"]
    out += [f"SELECT pk FROM {name} WHERE NOT (col3 <= {COL3_CUT})"]
  }
  out += ["CREATE TABLE s(i INTEGER)"]
  var parts: List[Str] = []
  var k = 0
  while k < 32 {
    if k > 0 { parts += [","] }
    parts += [f"({k})"]
    k += 1
  }
  out += ["INSERT INTO s VALUES" + parts.join("")]
  out += ["SELECT DISTINCT a.i + b.i * 32 AS v FROM s a, s b"]
  out
}

pure hex_digit(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { return byte - 48 }
  if byte >= 97 and byte <= 102 { return byte - 87 }
  if byte >= 65 and byte <= 70 { return byte - 55 }
  -1
}

proc decode_hex(text: Str) -> Result[Bytes, Str] {
  if text.byte_len() % 2 != 0 { return Err("odd hex length") }
  var values: List[Int] = []
  var index = 0
  while index < text.byte_len() {
    let high = hex_digit(text.byte_at(index) ?? -1)
    let low = hex_digit(text.byte_at(index + 1) ?? -1)
    if high < 0 or low < 0 { return Err("invalid hex digit") }
    values += [high * 16 + low]
    index += 2
  }
  match bytes.from_ints(values) {
    Ok(data) => Ok(data),
    Err(_) => Err("invalid bytes"),
  }
}

proc parse_responses(text: Str) -> Result[List[QueryResponse], Str] {
  var responses: List[QueryResponse] = []
  var rows: List[List[Str]] = []
  var errored = false
  var message = ""
  let lines = text.split(separator: "\n")
  for line in lines {
    if line == "end" {
      responses += [QueryResponse(errored: errored, message: message, rows: rows)]
      rows = []
      errored = false
      message = ""
    } else if line.starts_with("row\t") {
      let body = line.byte_slice(offset: 4)
      var cells: List[Str] = []
      if body != "" {
        for cell in body.split(separator: "\t") { cells += [cell] }
      }
      rows += [cells]
    } else if line.starts_with("err\t") {
      errored = true
      let fields = line.split(separator: "\t")
      if fields.len() >= 4 {
        match decode_hex(fields[3]) {
          Ok(data) => { message = data.utf8() ?? "" },
          Err(_) => { message = fields[3] },
        }
      }
    } else if line == "cols" or line.starts_with("cols\t") or line.starts_with("done\t") or line.starts_with("receipt\t") {
      continue
    } else if line == "" {
      continue
    } else {
      return Err("unexpected driver line: " + line)
    }
  }
  Ok(responses)
}

proc cell_key(cell) -> Str {
  let dynamic: Any = cell
  if dynamic == null {
    "n"
  } else if dynamic is Int {
    "i" + f"{dynamic}"
  } else if dynamic is Float {
    let bits = bytes.pack_float(dynamic, "binary64", "big") ?? b""
    "f" + bits.hex()
  } else if dynamic is Str {
    "t" + bytes.from_text(dynamic).hex()
  } else if dynamic is Bytes {
    "b" + dynamic.hex()
  } else {
    "?"
  }
}

proc sqlite_rows(rows) -> List[List[Str]] {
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

proc sort_keys(rows: List[List[Str]]) -> List[List[Str]] {
  var lines: List[Str] = []
  for row in rows {
    var parts: List[Str] = []
    for cell in row { parts += [cell] }
    lines += [parts.join("|")]
  }
  let sorted = lines |> sort()
  var out: List[List[Str]] = []
  for line in sorted { out += [[line]] }
  out
}

proc main() {
  let started = time.monotonic() ?? 0
  var rows_wanted = DEFAULT_ROWS
  if args.len() > 0 {
    match args[0].parse_int() {
      Ok(value) => { rows_wanted = value },
      Err(_) => {},
    }
  }
  let setup = setup_statements(rows_wanted)
  let cases = case_statements()
  var statements: List[Str] = []
  for sql in setup { statements += [sql] }
  for sql in cases { statements += [sql] }
  var lines: List[Str] = ["open\tm\t3a6d656d6f72793a\trwc"]
  for sql in statements {
    lines += ["exec\tm\t" + bytes.from_text(sql).hex()]
  }
  let input = bytes.from_text(lines.join("\n") + "\n")
  let exe = match driver_exe() {
    Ok(path) => path,
    Err(_) => p".work/tools/xsh",
  }
  let command = process.command_argv(exe, [exe.display(), DRIVER_ENTRY], stdin: input)
  let captured = match process.capture(command) {
    Ok(captured) => captured,
    Err(error) => { eprint "protocol capture failed"; exit 1 },
  }
  if !captured.status.ok {
    eprint f"driver exited nonzero status {captured.status.exit_code() ?? -1}"
    exit 1
  }
  let stdout = match captured.stdout.utf8() {
    Ok(text) => text,
    Err(_) => { eprint "driver output is not UTF-8"; exit 1 },
  }
  let responses = match parse_responses(stdout) {
    Ok(parsed) => parsed,
    Err(message) => { eprint f"malformed driver output: {message}"; exit 1 },
  }
  var comparisons = 0
  var mismatches = 0
  let expected_responses = 1 + statements.len()
  if responses.len() != expected_responses {
    eprint f"expected {expected_responses} driver responses, got {responses.len()}"
    exit 1
  }
  if responses[0].errored {
    eprint "open failed: " + responses[0].message
    exit 1
  }
  let db_path = p".work/tmp/tractability-check-cli_delete_oracle.db"
  let _ = db_path.remove()
  let odb = match sqlite.open(db_path) {
    Ok(db) => db,
    Err(error) => { eprint "sqlite open failed"; exit 1 },
  }
  for sql in setup {
    let _ = odb.execute(sql)?
  }
  var response_index = 1
  for sql in setup {
    let response = responses[response_index]
    response_index += 1
    comparisons += 1
    if response.errored {
      mismatches += 1
      if mismatches <= 10 { print f"MISMATCH setup error ({response.message}): {sql}" }
    }
  }
  for sql in cases {
    let response = responses[response_index]
    response_index += 1
    comparisons += 1
    if sql.starts_with("SELECT") {
      let oracle = match odb.query(sql) {
        Ok(answer) => sqlite_rows(answer.rows),
        Err(error) => { print f"MISMATCH sqlite query failed: {sql}"; exit 1 },
      }
      if response.errored {
        mismatches += 1
        if mismatches <= 10 { print f"MISMATCH query error ({response.message}): {sql}" }
      } else {
        let sorted_oracle = sort_keys(oracle)
        let sorted_actual = sort_keys(response.rows)
        if sorted_oracle.len() != sorted_actual.len() {
          mismatches += 1
          if mismatches <= 10 { print f"MISMATCH rows count expected {sorted_oracle.len()} actual {sorted_actual.len()}: {sql}" }
        } else {
          var i = 0
          while i < sorted_oracle.len() {
            if sorted_oracle[i] != sorted_actual[i] {
              mismatches += 1
              if mismatches <= 10 { print f"MISMATCH row {i}: {sql}" }
              break
            }
            i += 1
          }
        }
      }
    } else {
      let _ = odb.execute(sql)?
      if response.errored {
        mismatches += 1
        if mismatches <= 10 { print f"MISMATCH statement error ({response.message}): {sql}" }
      }
    }
  }
  let _ = odb.close()?
  let _ = db_path.remove()
  let elapsed = ((time.monotonic() ?? 0) - started) / 1000000
  let status_text = if mismatches == 0 { "PASS" } else { "FAIL" }
  print f"scenario cli_delete_shape rows={rows_wanted} statements={statements.len()} comparisons={comparisons} mismatches={mismatches} elapsed_ms={elapsed} status={status_text}"
  if mismatches != 0 { exit 1 }
}

main()
