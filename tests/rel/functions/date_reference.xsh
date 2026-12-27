use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.functions.date
use sqlite

type DbParameter = Union[Int, Float, Str, Bytes, Bool]?
type SqlCell = Union[Int, Float, Str, Bytes]?
type Case = {label: Str, name: Str, args: List[value.Value], now_ms: Int, oracle_name: Str, oracle_args: List[value.Value]}
type Counts = {name: Str, comparisons: Int, mismatches: Int}
type Draw = {value: Int, state: Int}
type Built = {expr: Str, params: List[DbParameter]}

const BASE_NOW = 1700000000123

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state_in: Int, bound: Int) -> Draw {
  let state = next_random(state_in)
  Draw(value: state % bound, state: state)
}

pure text(content: Str) -> value.Value {
  value.SqlText(bytes.from_text(content))
}

pure text_bytes(codes: List[Int]) -> value.Value {
  value.SqlText(bytes.from_ints(codes) ?? b"")
}

pure blob_value(content: Str) -> value.Value {
  value.SqlBlob(bytes.from_text(content))
}

pure blob_bytes(codes: List[Int]) -> value.Value {
  value.SqlBlob(bytes.from_ints(codes) ?? b"")
}

pure hex_digit(code: Int) -> Int {
  if code >= 48 and code <= 57 { return code - 48 }
  if code >= 97 and code <= 102 { return code - 87 }
  0
}

pure decode_hex(hex_text: Str) -> Bytes {
  var result: List[Int] = []
  var index = 0
  let length = hex_text.byte_len()
  while index + 1 < length {
    let high = hex_digit(hex_text.byte_at(index) ?? 0)
    let low = hex_digit(hex_text.byte_at(index + 1) ?? 0)
    result += [high * 16 + low]
    index += 2
  }
  bytes.from_ints(result) ?? b""
}

pure cell_string(cell: SqlCell) -> Str {
  let dynamic: Any = cell
  if dynamic is Str { return dynamic }
  ""
}

pure decode_oracle(row: List[SqlCell]) -> value.Value {
  let kind = cell_string(row[1])
  if kind == "null" { return value.SqlNull }
  if kind == "integer" {
    let dynamic: Any = row[2]
    if dynamic is Int { return value.SqlInt(dynamic) }
    return value.SqlNull
  }
  if kind == "real" {
    let dynamic: Any = row[2]
    if dynamic is Float { return value.SqlReal(dynamic) }
    return value.SqlNull
  }
  let data = decode_hex(cell_string(row[3]))
  if kind == "text" { return value.SqlText(data) }
  if kind == "blob" { return value.SqlBlob(data) }
  value.SqlNull
}

pure real_bits_equal(left: Float, right: Float) -> Bool {
  match bytes.pack_float(left, "binary64", "big") {
    Ok(a) => match bytes.pack_float(right, "binary64", "big") {
      Ok(b) => a == b
      Err(_) => false
    }
    Err(_) => false
  }
}

pure same_value(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right {
      value.SqlNull => true
      else => false
    }
    value.SqlInt(left_integer) => match right {
      value.SqlInt(right_integer) => left_integer == right_integer
      else => false
    }
    value.SqlReal(left_real) => match right {
      value.SqlReal(right_real) => real_bits_equal(left_real, right_real)
      else => false
    }
    value.SqlText(left_text) => match right {
      value.SqlText(right_text) => left_text == right_text
      else => false
    }
    value.SqlBlob(left_blob) => match right {
      value.SqlBlob(right_blob) => left_blob == right_blob
      else => false
    }
  }
}

pure show_value(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL"
    value.SqlInt(integer) => f"INT:{integer}"
    value.SqlReal(real_value) => {
      let hex = (bytes.pack_float(real_value, "binary64", "big") ?? b"").hex()
      f"REAL:{hex}"
    }
    value.SqlText(data) => f"TEXT:{data.hex()}"
    value.SqlBlob(data) => f"BLOB:{data.hex()}"
  }
}

pure show_args(args: List[value.Value]) -> Str {
  var parts: List[Str] = []
  for item in args { parts += [show_value(item)] }
  parts.join(" | ")
}

pure show_error(error_value: failure.DbError) -> Str {
  match error_value {
    failure.DbError.Sql {message} => f"Sql:{message}"
    failure.DbError.Unsupported {feature, message} => f"Unsupported:{feature}:{message}"
    else => "DbError"
  }
}

pure make_case(label: Str, name: Str, args: List[value.Value]) -> Case {
  Case(label: label, name: name, args: args, now_ms: BASE_NOW, oracle_name: name, oracle_args: args)
}

pure arg_expr(item: value.Value) -> Built {
  match item {
    value.SqlNull => Built(expr: "NULL", params: [])
    value.SqlInt(integer) => Built(expr: "?", params: [integer])
    value.SqlReal(real_value) => Built(expr: "?", params: [real_value])
    value.SqlText(data) => Built(expr: f"(+CAST(X'{data.hex()}' AS TEXT))", params: [])
    value.SqlBlob(data) => Built(expr: f"X'{data.hex()}'", params: [])
  }
}

pure call_expr(name: Str, args: List[value.Value]) -> Built {
  var parts: List[Str] = []
  var collected: List[DbParameter] = []
  for item in args {
    let built = arg_expr(item)
    parts += [built.expr]
    for parameter in built.params {
      collected += [parameter]
    }
  }
  let joined = parts.join(", ")
  Built(expr: f"{name}({joined})", params: collected)
}

pure c_string_bytes(data: Bytes) -> Bytes {
  let limit = data.len()
  var index = 0
  while index < limit and (data.byte_at(index) ?? 0) != 0 {
    index += 1
  }
  data[..index]
}

pure equals_ci_bytes(data: Bytes, literal: Str) -> Bool {
  let lit = bytes.from_text(literal)
  if data.len() != lit.len() { return false }
  var index = 0
  while index < data.len() {
    let a = data.byte_at(index) ?? 0
    let b = lit.byte_at(index) ?? 0
    let lower_a = if a >= 65 and a <= 90 { a + 32 } else { a }
    let lower_b = if b >= 65 and b <= 90 { b + 32 } else { b }
    if lower_a != lower_b { return false }
    index += 1
  }
  true
}

pure first_text_bytes(item: value.Value) -> Bytes? {
  match item {
    value.SqlText(data) => c_string_bytes(data)
    value.SqlBlob(data) => c_string_bytes(data)
    else => null
  }
}

pure oracle_args_for(current: Case) -> List[value.Value] {
  if current.oracle_args.len() == 0 { return current.oracle_args }
  let date_index = if current.oracle_name == "strftime" { 1 } else { 0 }
  if date_index >= current.oracle_args.len() { return current.oracle_args }
  let head = first_text_bytes(current.oracle_args[date_index])
  if head == null { return current.oracle_args }
  let cleaned = head ?? b""
  var replacement: List[value.Value] = []
  var index = 0
  while index < date_index {
    replacement += [current.oracle_args[index]]
    index += 1
  }
  if equals_ci_bytes(cleaned, "now") {
    replacement += [text(timestamp_text(current.now_ms))]
  } else if equals_ci_bytes(cleaned, "subsec") or equals_ci_bytes(cleaned, "subsecond") {
    replacement += [text(timestamp_text(current.now_ms))]
    replacement += [text("subsec")]
  } else {
    return current.oracle_args
  }
  index = date_index + 1
  while index < current.oracle_args.len() {
    replacement += [current.oracle_args[index]]
    index += 1
  }
  replacement
}

pure oracle_row_sql(nrows: Int) -> Str {
  var rows: List[Str] = []
  var index = 0
  while index < nrows {
    rows += [f"({index})"]
    index += 1
  }
  "WITH ids(id) AS (VALUES " + rows.join(", ") + ")"
}

proc native_value(c: Case) -> Result[value.Value?, failure.DbError] {
  var args: List[relation.Operand] = []
  for item in c.args {
    args += [relation.Operand(value: item, affinity: value.NoAffinity, collation: null, explicit: false, json: false)]
  }
  let facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: c.now_ms)
  date.call(c.name, args, facts)
}

proc run_oracle_cases(db, name: Str, cases: List[Case], report_limit: Int) -> Result[Counts] {
  var mismatches = 0
  var comparisons = 0
  var reported = 0
  var start = 0
  let total = cases.len()
  let batch = 150
  while start < total {
    let end = if start + batch < total { start + batch } else { total }
    var rows: List[Str] = []
    var params: List[DbParameter] = []
    var i = start
    while i < end {
      let current = cases[i]
      let built = call_expr(current.oracle_name, oracle_args_for(current))
      for parameter in built.params {
        params += [parameter]
      }
      rows += [f"({i - start}, {built.expr})"]
      i += 1
    }
    let sql = "WITH batch(id, e) AS (VALUES " + rows.join(", ") + ") SELECT id, typeof(e), CASE typeof(e) WHEN 'integer' THEN e WHEN 'real' THEN CASE WHEN (e > 1.7976931348623157e308 OR e < -1.7976931348623157e308) THEN NULL ELSE e END ELSE NULL END, CASE typeof(e) WHEN 'text' THEN lower(hex(CAST(e AS BLOB))) WHEN 'blob' THEN lower(hex(e)) ELSE '' END FROM batch ORDER BY id"
    let out = db.query(sql, params)?
    var row_index = 0
    while row_index < out.rows.len() {
      let current_index = start + row_index
      let current = cases[current_index]
      let oracle_value = decode_oracle(out.rows[row_index])
      comparisons += 1
      match native_value(current) {
        Ok(optional) => match optional {
          null => {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"MISMATCH {name} {current.label} {current.name} [{show_args(current.args)}]: native missing result sqlite={show_value(oracle_value)}"
            }
          }
          else => {
            let actual = optional ?? value.SqlNull
            if !same_value(actual, oracle_value) {
              mismatches += 1
              if reported < report_limit {
                reported += 1
                print f"MISMATCH {name} {current.label} {current.name} [{show_args(current.args)}]: native={show_value(actual)} sqlite={show_value(oracle_value)}"
              }
            }
          }
        }
        Err(error_value) => {
          mismatches += 1
          if reported < report_limit {
            reported += 1
            print f"MISMATCH {name} {current.label} {current.name} [{show_args(current.args)}]: native error {show_error(error_value)} sqlite={show_value(oracle_value)}"
          }
        }
      }
      row_index += 1
    }
    start = end
  }
  Ok(Counts(name: name, comparisons: comparisons, mismatches: mismatches))
}

pure native_error_message(error_value: failure.DbError) -> Str {
  match error_value {
    failure.DbError.Sql {message} => message
    failure.DbError.TooBig {message} => message
    failure.DbError.ResourceLimit {message} => message
    else => "unclassified"
  }
}

pure oracle_error_code(raw: Str) -> Int {
  let at = raw.find("Error code ")
  if at == null { return -1 }
  var i = (at ?? 0) + 11
  var value = 0
  var going = true
  while going and i < raw.byte_len() {
    let b = raw.byte_at(i) ?? 0
    if b >= 48 and b <= 57 {
      value = value * 10 + (b - 48)
      i += 1
    } else {
      going = false
    }
  }
  value
}

pure oracle_error_message(raw: Str) -> Str {
  var start = 0
  var search_from = 0
  var going = true
  while going {
    let found = raw.find(": ", search_from)
    if found == null {
      going = false
    } else {
      let at = found ?? 0
      start = at + 2
      search_from = start
    }
  }
  raw.byte_slice(start, raw.byte_len() - start)
}

proc run_error_cases(db, name: Str, cases: List[Case], report_limit: Int) -> Result[Counts] {
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  for current in cases {
    let built = call_expr(current.oracle_name, oracle_args_for(current))
    let sql = f"SELECT {built.expr}"
    let oracle_result = db.query(sql, built.params)
    let native_result = native_value(current)
    comparisons += 1
    match oracle_result {
      Ok(_) => {
        mismatches += 1
        if reported < report_limit {
          reported += 1
          print f"ERROR CASE {name} {current.label} {current.name}: oracle succeeded"
        }
      },
      Err(raw) => {
        let oracle_message = oracle_error_message(raw.message)
        let oracle_code = oracle_error_code(raw.message)
        match native_result {
          Ok(_) => {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"ERROR CASE {name} {current.label} {current.name}: native succeeded oracle={oracle_message}"
            }
          },
          Err(error_value) => {
            let native_message = native_error_message(error_value)
            let native_code = failure.result_code(error_value).primary
            if native_message != oracle_message or native_code != oracle_code {
              mismatches += 1
              if reported < report_limit {
                reported += 1
                print f"ERROR CASE {name} {current.label} {current.name}: native={native_message} code={native_code} oracle={oracle_message} code={oracle_code}"
              }
            }
          }
        }
      }
    }
  }
  Ok(Counts(name: name, comparisons: comparisons, mismatches: mismatches))
}

pure pad3(value_in: Int) -> Str {
  let raw = f"{value_in}"
  if raw.byte_len() == 1 { return "00" + raw }
  if raw.byte_len() == 2 { return "0" + raw }
  raw
}

pure pad2(value_in: Int) -> Str {
  let raw = f"{value_in}"
  if raw.byte_len() == 1 { return "0" + raw }
  raw
}

pure pad4(value_in: Int) -> Str {
  let raw = f"{value_in}"
  if raw.byte_len() == 1 { return "000" + raw }
  if raw.byte_len() == 2 { return "00" + raw }
  if raw.byte_len() == 3 { return "0" + raw }
  raw
}

pure civil_year_month_day(days: Int) -> List[Int] {
  let z = days + 719468
  let era = z / 146097
  let doe = z - era * 146097
  let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
  var year = yoe + era * 400
  let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
  let mp = (5 * doy + 2) / 153
  let day = doy - (153 * mp + 2) / 5 + 1
  let month = if mp < 10 { mp + 3 } else { mp - 9 }
  if month <= 2 { year += 1 }
  [year, month, day]
}

pure timestamp_text(now_ms: Int) -> Str {
  let days = now_ms / 86400000
  let day_ms = now_ms - days * 86400000
  let ymd = civil_year_month_day(days)
  let seconds = day_ms / 1000
  let millis = day_ms - seconds * 1000
  let hour = seconds / 3600
  let minute = (seconds % 3600) / 60
  let second = seconds % 60
  f"{pad4(ymd[0])}-{pad2(ymd[1])}-{pad2(ymd[2])} {pad2(hour)}:{pad2(minute)}:{pad2(second)}.{pad3(millis)}"
}

pure now_base(now_ms: Int) -> List[value.Value] {
  [text(timestamp_text(now_ms))]
}

pure modifier_unit(index: Int) -> Str {
  match index {
    0 => "second"
    1 => "minute"
    2 => "hour"
    3 => "day"
    4 => "month"
    else => "year"
  }
}

pure make_unsupported_case(label: Str, name: Str, args: List[value.Value]) -> Case {
  Case(label: label, name: name, args: args, now_ms: BASE_NOW, oracle_name: name, oracle_args: args)
}

pure timediff_oracle_arg(item: value.Value) -> value.Value {
  match item {
    value.SqlText(data) => {
      let head = c_string_bytes(data)
      if equals_ci_bytes(head, "now") { return text(timestamp_text(BASE_NOW)) }
      item
    },
    value.SqlBlob(data) => {
      let head = c_string_bytes(data)
      if equals_ci_bytes(head, "now") { return text(timestamp_text(BASE_NOW)) }
      item
    },
    else => item,
  }
}

pure timediff_case(label: Str, first: value.Value, second: value.Value) -> Case {
  let oracle_first = timediff_oracle_arg(first)
  let oracle_second = timediff_oracle_arg(second)
  Case(label: label, name: "timediff", args: [first, second], now_ms: BASE_NOW, oracle_name: "timediff", oracle_args: [oracle_first, oracle_second])
}

pure timediff_cases_for(timestamps: List[value.Value]) -> List[Case] {
  var cases: List[Case] = []
  let fixed_pairs: List[List[value.Value]] = [
    [text("2024-01-02"), text("2024-01-01")],
    [text("2024-01-01"), text("2024-01-02")],
    [text("2024-01-01"), text("2024-01-01")],
    [text("2024-02-29"), text("2024-01-31")],
    [text("2024-01-31"), text("2024-02-29")],
    [text("2024-01-01"), text("2023-01-01")],
    [text("2025-01-01"), text("2024-12-31")],
    [text("9999-12-31"), text("0000-01-01")],
    [text("2024-01-01"), text("9999-12-31")],
    [text("2024-01-01 12:00:00.500"), text("2024-01-01 12:00:00")],
    [text("2024-01-01 12:00:00"), text("2024-01-01 12:00:00.250")],
    [text("2024-02-29 12:34:56"), text("2024-01-31 11:33:55.250")],
    [text("2024-01-01 12:00:00.001"), text("2024-01-01")],
    [text("2024-01-01 12:00:00.999"), text("2024-01-01")],
    [text("2024-01-01 12:00:00.123"), text("2024-01-01")],
    [text("2024-03-01"), text("2024-03-15")],
    [text("2024-03-15"), text("2024-03-01")],
    [text("2024-05-10"), text("2024-04-20")],
    [text("2024-01-05"), text("2023-12-20")],
    [text("2024-01-01 12:00:00+05:30"), text("2024-01-01 06:30:00")],
    [text("-4713-11-25"), text("9999-12-31 23:59:59.999")],
    [text("9999-12-31 23:59:59.999"), text("-4713-11-25")],
    [text("-4713-11-25 00:00:00"), text("-4713-11-25 00:00:00")],
    [text("2020-01-01T12:34:56Z"), text("2020-01-01T12:34:56")],
    [text("2020-01-01 12:34"), text("2020-01-01 12:00")],
    [value.SqlInt(0), text("1970-01-01")],
    [text("1970-01-01"), value.SqlInt(0)],
    [value.SqlReal(2440587.5), text("1970-01-01")],
    [value.SqlReal(5373484.5), text("1970-01-01")],
    [value.SqlReal(-1.0), text("1970-01-01")],
    [value.SqlInt(2451545), value.SqlReal(2451544.25)],
    [value.SqlNull, text("2024-01-01")],
    [text("2024-01-01"), value.SqlNull],
    [text("bad"), text("2024-01-01")],
    [text("2024-01-01"), text("bad")],
    [text("2024-01-01é"), text("2024-01-01")],
    [blob_value("2024-01-02"), text("2024-01-01")],
    [text("2024-01-01"), text("2024-01-01 24:00:00")],
    [text("2024-01-01"), text("2024-01-01 24:00:00.001")],
    [text("2024-02-31"), text("2024-03-01")],
    [text("2024-01-01 00:00:00"), text("2023-12-31 23:59:59.999")],
  ]
  var index = 0
  for pair in fixed_pairs {
    cases += [make_case(f"timediff_{index}", "timediff", pair)]
    index += 1
  }
  let now_text = timestamp_text(BASE_NOW)
  let now_first_args: List[value.Value] = [text("now"), text("2024-01-01")]
  let now_first_oracle: List[value.Value] = [text(now_text), text("2024-01-01")]
  cases += [Case(label: "timediff_now_first", name: "timediff", args: now_first_args, now_ms: BASE_NOW, oracle_name: "timediff", oracle_args: now_first_oracle)]
  let now_second_args: List[value.Value] = [text("2024-01-01"), text("now")]
  let now_second_oracle: List[value.Value] = [text("2024-01-01"), text(now_text)]
  cases += [Case(label: "timediff_now_second", name: "timediff", args: now_second_args, now_ms: BASE_NOW, oracle_name: "timediff", oracle_args: now_second_oracle)]
  let subsec_args: List[value.Value] = [text("subsec"), text("2024-01-01")]
  let subsec_oracle: List[value.Value] = [text(now_text), text("2024-01-01")]
  cases += [Case(label: "timediff_subsec_first", name: "timediff", args: subsec_args, now_ms: BASE_NOW, oracle_name: "timediff", oracle_args: subsec_oracle)]
  var seed = 20261226
  var random_index = 0
  while random_index < 1200 {
    let y1 = draw_below(seed, 10000)
    seed = y1.state
    let m1 = draw_below(seed, 12)
    seed = m1.state
    let d1 = draw_below(seed, 28)
    seed = d1.state
    let h1 = draw_below(seed, 24)
    seed = h1.state
    let mi1 = draw_below(seed, 60)
    seed = mi1.state
    let s1 = draw_below(seed, 60)
    seed = s1.state
    let ms1 = draw_below(seed, 1000)
    seed = ms1.state
    let y2 = draw_below(seed, 10000)
    seed = y2.state
    let m2 = draw_below(seed, 12)
    seed = m2.state
    let d2 = draw_below(seed, 28)
    seed = d2.state
    let h2 = draw_below(seed, 24)
    seed = h2.state
    let mi2 = draw_below(seed, 60)
    seed = mi2.state
    let s2 = draw_below(seed, 60)
    seed = s2.state
    let ms2 = draw_below(seed, 1000)
    seed = ms2.state
    let first = text(f"{pad4(y1.value)}-{pad2(m1.value + 1)}-{pad2(d1.value + 1)} {pad2(h1.value)}:{pad2(mi1.value)}:{pad2(s1.value)}.{pad3(ms1.value)}")
    let second = text(f"{pad4(y2.value)}-{pad2(m2.value + 1)}-{pad2(d2.value + 1)} {pad2(h2.value)}:{pad2(mi2.value)}:{pad2(s2.value)}.{pad3(ms2.value)}")
    cases += [make_case(f"timediff_random_{random_index}", "timediff", [first, second])]
    random_index += 1
  }
  var mixed_index = 0
  while mixed_index < 300 {
    let i1 = draw_below(seed, timestamps.len())
    seed = i1.state
    let i2 = draw_below(seed, timestamps.len())
    seed = i2.state
    cases += [timediff_case(f"timediff_mixed_{mixed_index}", timestamps[i1.value], timestamps[i2.value])]
    mixed_index += 1
  }
  cases
}

pure limit_cases() -> List[Case] {
  var cases: List[Case] = []
  var mods: List[value.Value] = [text("2024-01-01")]
  var plus_mods: List[value.Value] = [text("2024-01-01")]
  var index = 0
  while index < 999 {
    mods += [text("auto")]
    plus_mods += [text("+0 day")]
    index += 1
  }
  cases += [make_case("date_1000_args", "date", mods)]
  cases += [make_case("datetime_1000_args", "datetime", plus_mods)]
  var fmt_args: List[value.Value] = [text("%Y-%m-%d"), text("2024-01-01")]
  var fmt_index = 0
  while fmt_index < 998 {
    fmt_args += [text("+0 day")]
    fmt_index += 1
  }
  cases += [make_case("strftime_1000_args", "strftime", fmt_args)]
  cases
}

pure date_error_cases() -> List[Case] {
  var cases: List[Case] = [
    make_case("timediff_err_0", "timediff", []),
    make_case("timediff_err_1", "timediff", [text("2024-01-01")]),
    make_case("timediff_err_3", "timediff", [text("2024-01-01"), text("2024-01-02"), text("subsec")]),
  ]
  var date_args: List[value.Value] = [text("2024-01-01")]
  var index = 0
  while index < 1000 {
    date_args += [text("auto")]
    index += 1
  }
  cases += [make_case("date_err_1001", "date", date_args)]
  cases += [make_case("time_err_1001", "time", date_args)]
  cases += [make_case("datetime_err_1001", "datetime", date_args)]
  cases += [make_case("julianday_err_1001", "julianday", date_args)]
  cases += [make_case("unixepoch_err_1001", "unixepoch", date_args)]
  var strf_args: List[value.Value] = [text("%Y"), text("2024-01-01")]
  var strf_index = 0
  while strf_index < 999 {
    strf_args += [text("auto")]
    strf_index += 1
  }
  cases += [make_case("strftime_err_1001", "strftime", strf_args)]
  var long_datetime: List[value.Value] = [text("2024-01-01")]
  var long_index = 0
  while long_index < 1285 {
    long_datetime += [text("+0 day")]
    long_index += 1
  }
  cases += [make_case("datetime_err_1286", "datetime", long_datetime)]
  cases += [make_case("timediff_err_1001", "timediff", date_args)]
  cases
}

proc main() {
  let db = sqlite.memory()?
  let version_rows = db.query("SELECT sqlite_version()", [])?
  var sqlite_version = ""
  for row in version_rows.rows {
    sqlite_version = cell_string(row[0])
  }
  print f"sqlite_version={sqlite_version}"
  if sqlite_version != "3.54.1" {
    print "DATE REFERENCE FAILED: SQLite 3.54.1 is the date oracle"
    exit 1
  }

  let timestamps: List[value.Value] = [
    text("2020-01-01"),
    text("2020-02-29"),
    text("2019-02-29"),
    text("2023-02-31"),
    text("2021-04-31"),
    text("2000-02-29"),
    text("1900-02-29"),
    text("2100-02-29"),
    text("1999-12-31 23:59:59"),
    text("2000-01-01 00:00:00"),
    text("2020-02-29 12:34:56.789"),
    text("2020-01-01 12:34:56.123456789"),
    text("2020-01-01 12:34:56.9999"),
    text("2020-01-01 24:00:00"),
    text("2020-01-01 24:00:00.000"),
    text("2020-01-01 24:00:01"),
    text("2020-01-01 24:01:00"),
    text("2020-01-01 12:34"),
    text("2020-01-01T12:34:56"),
    text("2020-01-01 12:34:56+05:30"),
    text("2020-01-01 12:34:56-08:00"),
    text("2020-01-01 12:34:56Z"),
    text("2020-01-01 12:34:56z"),
    text("2020-01-01 12:34:56+00:00"),
    text("2020-01-01 12:34:56 +01:00"),
    text("2020-01-01 12:34:56+14:00"),
    text("2020-01-01 12:34:56+14:01"),
    text("2020-01-01 12:34:56+15:00"),
    text("2020-01-01 12:34:56-14:00"),
    text("2020-01-01 12:34:56+00:60"),
    text("2020-01-01 12:34:56+05:3"),
    text("2020-01-01 12:34:56+05:30:00"),
    text("2020-01-01 12:34:56  "),
    text("2020-01-01 12:34:56\ttab"),
    text("2020-01-01   12:34:56"),
    text("2020-01-01T12:34:56Z"),
    text("2020-01-01 12:34:56.5+01:00"),
    text("2020-01-01 12:34:56.5 Z"),
    text("0000-01-01"),
    text("0000-01-01 00:00:00"),
    text("0000-12-31 23:59:59.999"),
    text("0001-01-01 00:00:00"),
    text("0001-01-01 12:00:00"),
    text("-0001-01-01"),
    text("-0001-12-31 23:59:59"),
    text("-0002-02-29"),
    text("-4713-11-24 12:00:00"),
    text("-4713-11-25 00:00:00"),
    text("-4713-11-23 23:59:59"),
    text("-4714-12-31"),
    text("9999-12-31 23:59:59"),
    text("9999-12-31 23:59:59.999"),
    text("9999-12-31 23:59:59.9999"),
    text("9999-12-31 23:59:59.999999"),
    text("10000-01-01"),
    text("10000-01-01 00:00:00"),
    text("-10000-01-01"),
    text("12:34:56"),
    text("12:34:56.789"),
    text("00:00:00"),
    text("24:00:00"),
    text("24:00:00.000"),
    text("24:00:01"),
    text("23:59:59.999999"),
    text("00:00:00.0"),
    text("00:00:00."),
    text("12:00"),
    text("12"),
    text("0"),
    text("1"),
    text("-1"),
    text("2451545"),
    text("2451545.5"),
    text("5373484.4999999"),
    text("5373484.5"),
    text("5373484.4"),
    text("1700000000"),
    text("1700000000.123"),
    text("1e3"),
    text("1.5e2"),
    text("1e400"),
    text("-1e400"),
    text("1e-10"),
    text("0.0000001"),
    text(" 12 "),
    text("12abc"),
    text("12.5days"),
    text("+123"),
    text("-123.5"),
    value.SqlInt(0),
    value.SqlInt(1),
    value.SqlInt(-1),
    value.SqlInt(2451545),
    value.SqlInt(5373485),
    value.SqlInt(1700000000),
    value.SqlInt(253402300799),
    value.SqlInt(253402300800),
    value.SqlReal(0.0),
    value.SqlReal(1.5),
    value.SqlReal(2451545.5),
    value.SqlReal(5373484.4999999),
    value.SqlReal(5373484.5),
    value.SqlReal(1700000000.25),
    value.SqlReal(-1.0),
    value.SqlReal(1e30),
    value.SqlNull,
    text(""),
    text("nowx"),
    text("now "),
    text(" subsec"),
    text("NOW"),
    text("yesterday"),
    text("2020-1-1"),
    text("2020-01-1"),
    text("2020-13-01"),
    text("2020-00-01"),
    text("2020-01-32"),
    text("2020-01-00"),
    text("2020-01-01 junk"),
    text("2020-01-01Z"),
    text(" 2020-01-01"),
    text("2020-01-01 "),
    text("2020-01-01\t12:00:00"),
    text("2020-01-01\n12:00:00"),
    text_bytes([50, 48, 50, 48, 45, 48, 49, 45, 48, 49, 0, 106, 117, 110, 107]),
    text_bytes([0]),
    text_bytes([255, 48, 48]),
    blob_value("2020-01-01"),
    blob_value("12:00:00"),
    blob_bytes([0]),
  ]

  let modifiers: List[value.Value] = [
    text("auto"),
    text("ceiling"),
    text("end of day"),
    text("end of month"),
    text("end of year"),
    text("floor"),
    text("julianday"),
    text("subsec"),
    text("subsecond"),
    text("unixepoch"),
    text("weekday 0"),
    text("weekday 1"),
    text("weekday 2"),
    text("weekday 3"),
    text("weekday 4"),
    text("weekday 5"),
    text("weekday 6"),
    text("weekday -1"),
    text("weekday -2"),
    text("weekday -3"),
    text("weekday -4"),
    text("weekday -5"),
    text("weekday -6"),
    text("weekday +1"),
    text("weekday 7"),
    text("weekday 6.5"),
    text("weekday -6 "),
    text("weekday 1-"),
    text("weekday 1x"),
    text("start of day"),
    text("start of month"),
    text("start of year"),
    text("start of week"),
    text("start of"),
    text("end of"),
    text("AUTO"),
    text("Ceiling"),
    text("Floor"),
    text("JulianDay"),
    text("SubSec"),
    text("UNIXEPOCH"),
    text("+1 day"),
    text("-1 day"),
    text("+1.5 days"),
    text("+0.001 seconds"),
    text("-0.001 seconds"),
    text("+1 month"),
    text("-1 month"),
    text("+1.9 months"),
    text("-1.9 months"),
    text("+1 year"),
    text("-1 year"),
    text("+2.5 years"),
    text("+5 hours"),
    text("+5 minutes"),
    text("+5 seconds"),
    text("+5 days"),
    text("+5 months"),
    text("+5 years"),
    text("+1 second"),
    text("+1 seconds"),
    text("+1 minute"),
    text("+1 minutes"),
    text("+1 hour"),
    text("+1 hours"),
    text("+1 days"),
    text("+1 months"),
    text("+1 years"),
    text("+1.5 minutes"),
    text("+1.5 hours"),
    text("+1.5 days"),
    text("+.5 days"),
    text("-.5 days"),
    text("+1e2 days"),
    text("+1e1 seconds"),
    text("12:30"),
    text("+12:30"),
    text("-12:30"),
    text("+12:30:45.5"),
    text("-00:00:00.001"),
    text("+00:00:00.001"),
    text("+23:59:59.999"),
    text("-23:59:59.999"),
    text("+24:00:00"),
    text("+24:00:01"),
    text("12:30:45.5"),
    text("-0:30"),
    text("1:30"),
    text("+0000-01-01"),
    text("-0001-00-00"),
    text("+0001-11-30"),
    text("+0001-12-00"),
    text("+0001-00-31"),
    text("-0001-00-00 12:30:00.5"),
    text("+0000-00-00 12:30:00.5"),
    text("+0001-00-00 24:00:00"),
    text("+10000-01-01"),
    text("-10000-01-01"),
    text("+9999-11-30"),
    text("+0001-01-01 junk"),
    text("+0001-01-01 "),
    text("+0001-01-01\t12:30:00"),
    text("+0000-01-01 12:30"),
    text("+0000-01-01 12:30:00Z"),
    text("auto "),
    text(" auto"),
    text_bytes([97, 117, 116, 111, 0, 106, 117, 110, 107]),
    text("localtimex"),
    text("utcx"),
    text("bogus"),
    text(""),
    text(" "),
    text("+"),
    text("-"),
    text("+ "),
    text("+1"),
    text("+1 "),
    text("+ day"),
    text("+1day"),
    text("+1 day extra"),
    text("+1 dayx"),
    text("+1 days "),
    text("+1.5 months "),
    text("+1.2.3 days"),
    text("+1e days"),
    text("+1e999 days"),
    text("1 day"),
    text("1 days"),
    text("-1 months"),
    text("12345 days"),
    text("123456789 days"),
    text("+176546 months"),
    text("+176545.999 months"),
    text("+176546 months"),
    text("-176546 months"),
    text("+14713 years"),
    text("-14713 years"),
    text("+14712 years"),
    text("+5373485 days"),
    text("-5373485 days"),
    text("+5373484 days"),
    text("+464269992787968 seconds"),
    text("+464269992787969 seconds"),
    text("-464269992787968 seconds"),
    text("+7737900007424 minutes"),
    text("+7737900007424 seconds"),
    text("+128969998336 hours"),
    text("+1 DAY"),
    text("+1 Days"),
    text("+1 SECOND"),
    text("+1 Seconds"),
    value.SqlInt(5),
    value.SqlReal(1.5),
    value.SqlNull,
    blob_value("+1 day"),
    blob_value("auto"),
    text_bytes([43, 49, 32, 100, 97, 121, 0, 120]),
    text_bytes([97, 117, 116, 111]),
  ]

  let formats: List[value.Value] = [
    text("%Y-%m-%d %H:%M:%S"),
    text("%Y-%m-%dT%H:%M:%S"),
    text("%F %T"),
    text("%F %R"),
    text("%F"),
    text("%T"),
    text("%R"),
    text("%Y"),
    text("%G"),
    text("%g"),
    text("%m"),
    text("%d"),
    text("%e"),
    text("%j"),
    text("%H"),
    text("%k"),
    text("%I"),
    text("%l"),
    text("%M"),
    text("%S"),
    text("%f"),
    text("%s"),
    text("%J"),
    text("%p"),
    text("%P"),
    text("%u"),
    text("%w"),
    text("%U"),
    text("%V"),
    text("%W"),
    text("%%"),
    text("%Y|%m|%d|%H|%M|%S"),
    text("%C"),
    text("%D"),
    text("%x"),
    text("%Q"),
    text("%"),
    text("abc%"),
    text("%%Y"),
    text("a%%b%Yc%%d"),
    text(""),
    text("literal"),
    text("tab\thex\\x"),
    text_bytes([37, 89, 0, 37, 109]),
    value.SqlNull,
    blob_value("%Y-%m-%d"),
    text_bytes([37, 89, 0, 37, 109]),
    text_bytes([255, 37, 89, 254]),
  ]

  var fixed_cases: List[Case] = []
  var timestamp_index = 0
  while timestamp_index < timestamps.len() {
    let item = timestamps[timestamp_index]
    let args: List[value.Value] = [item]
    fixed_cases += [make_case(f"date_ts_{timestamp_index}", "date", args)]
    fixed_cases += [make_case(f"time_ts_{timestamp_index}", "time", args)]
    fixed_cases += [make_case(f"datetime_ts_{timestamp_index}", "datetime", args)]
    fixed_cases += [make_case(f"julianday_ts_{timestamp_index}", "julianday", args)]
    fixed_cases += [make_case(f"unixepoch_ts_{timestamp_index}", "unixepoch", args)]
    let fmt_args: List[value.Value] = [text("%Y-%m-%d %H:%M:%S"), item]
    fixed_cases += [make_case(f"strftime_ts_{timestamp_index}", "strftime", fmt_args)]
    timestamp_index += 1
  }

  var format_cases: List[Case] = []
  let format_timestamps: List[value.Value] = [
    text("2020-01-01"),
    text("2020-02-29 15:04:05.678"),
    text("2019-12-31 23:59:59.999"),
    text("2000-01-01 00:00:00"),
    text("1999-12-31 23:59:59"),
    text("1970-01-01 00:00:00"),
    text("1969-12-31 23:59:59.999"),
    text("2023-11-14 22:13:20.123"),
    text("2020-01-05 12:00:00"),
    text("2020-01-06 12:00:00"),
    text("2020-01-01"),
    text("2020-12-31"),
    text("0000-01-01 00:00:00"),
    text("0000-12-31 12:00:00"),
    text("-0001-01-01 00:00:00"),
    text("-0001-12-31 23:59:59"),
    text("-4713-11-25 00:00:00"),
    text("9999-12-31 23:59:59.999"),
    text("2020-01-01"),
    value.SqlNull,
  ]
  var format_index = 0
  while format_index < formats.len() {
    var ts_index = 0
    while ts_index < 14 {
      let ts = format_timestamps[ts_index]
      let args: List[value.Value] = [formats[format_index], ts]
      format_cases += [make_case(f"fmt_{format_index}_{ts_index}", "strftime", args)]
      ts_index += 1
    }
    format_index += 1
  }
  var extra_format_cases: List[Case] = []
  var extra_index = 14
  while extra_index < format_timestamps.len() {
    let fmt_args: List[value.Value] = [text("%Y|%m|%d|%H|%M|%S|%j|%J|%s|%f|%u|%w|%U|%V|%W|%G|%g|%I|%l|%k|%p|%P|%R|%T|%%"), format_timestamps[extra_index]]
    extra_format_cases += [make_case(f"fmt_boundary_{extra_index}", "strftime", fmt_args)]
    extra_format_cases += [make_case(f"fmt_boundary_subsec_{extra_index}", "strftime", [text("%f|%s"), format_timestamps[extra_index], text("subsec")])]
    extra_index += 1
  }
  format_cases += extra_format_cases

  var modifier_cases: List[Case] = []
  let modifier_timestamps: List[value.Value] = [
    text("2020-01-01"),
    text("2020-01-31"),
    text("2020-02-29 12:34:56.789"),
    text("2019-02-29"),
    text("2023-02-31"),
    text("2019-12-31 23:59:59.999"),
    text("2000-01-01 00:00:00"),
    text("1970-01-01 00:00:00"),
    text("1969-12-31 23:59:59.999"),
    text("0000-01-01"),
    text("9999-12-31 23:59:59.999"),
    text("-0001-01-01"),
    text("-4713-11-25 00:00:00"),
    text("2451545"),
    text("1700000000"),
    value.SqlInt(2451545),
    value.SqlReal(2451545.5),
    value.SqlInt(1700000000),
  ]
  var mt_index = 0
  while mt_index < modifier_timestamps.len() {
    let ts = modifier_timestamps[mt_index]
    var mod_index = 0
    while mod_index < modifiers.len() {
      let mod_value = modifiers[mod_index]
      let args: List[value.Value] = [ts, mod_value]
      modifier_cases += [make_case(f"mod_date_{mt_index}_{mod_index}", "date", args)]
      modifier_cases += [make_case(f"mod_datetime_{mt_index}_{mod_index}", "datetime", args)]
      if mod_index % 5 == 0 {
        modifier_cases += [make_case(f"mod_time_{mt_index}_{mod_index}", "time", args)]
        modifier_cases += [make_case(f"mod_jd_{mt_index}_{mod_index}", "julianday", args)]
        modifier_cases += [make_case(f"mod_unix_{mt_index}_{mod_index}", "unixepoch", args)]
      }
      mod_index += 1
    }
    mt_index += 1
  }

  var chain_cases: List[Case] = []
  let chain_modifiers: List[value.Value] = [
    text("+1 month"),
    text("floor"),
    text("ceiling"),
    text("+1 day"),
    text("-1 day"),
    text("start of month"),
    text("end of month"),
    text("start of day"),
    text("end of day"),
    text("start of year"),
    text("end of year"),
    text("weekday 1"),
    text("weekday -1"),
    text("subsec"),
    text("auto"),
    text("unixepoch"),
    text("julianday"),
    text("+2 hours"),
    text("-30 minutes"),
    text("+0.5 seconds"),
    text("-0.5 seconds"),
    text("+1 year"),
    text("-1 year"),
    text("+12:30:45.5"),
    text("-00:00:00.5"),
    text("+0001-00-00"),
    text("-0001-00-00"),
  ]
  let chain_timestamps: List[value.Value] = [
    text("2020-01-31"),
    text("2020-02-29 12:34:56.789"),
    text("2019-12-31 23:59:59.999"),
    text("2000-01-01 00:00:00"),
    text("1700000000"),
    text("2451545.5"),
    value.SqlInt(1700000000),
    value.SqlReal(2451545.5),
  ]
  var ci = 0
  while ci < chain_timestamps.len() {
    var m1 = 0
    while m1 < chain_modifiers.len() {
      let args: List[value.Value] = [chain_timestamps[ci], chain_modifiers[m1], chain_modifiers[(m1 + 7) % chain_modifiers.len()]]
      chain_cases += [make_case(f"chain_{ci}_{m1}", "datetime", args)]
      let second_args: List[value.Value] = [chain_timestamps[ci], chain_modifiers[m1]]
      chain_cases += [make_case(f"chain_single_{ci}_{m1}", "datetime", second_args)]
      m1 += 1
    }
    ci += 1
  }

  var now_cases: List[Case] = []
  let now_values: List[Int] = [
    0,
    1000,
    10000,
    10009,
    999,
    1700000000123,
    1700000000999,
    1577836800000,
    946684800500,
    1234567890123,
    2000000000000,
    253402300799999,
  ]
  let now_rests: List[List[value.Value]] = [
    [],
    [text("subsec")],
    [text("start of day")],
    [text("end of month")],
    [text("+1 day")],
    [text("+1.5 seconds")],
    [text("weekday 1")],
    [text("floor")],
    [text("+1 month")],
  ]
  let now_functions: List[Str] = ["date", "time", "datetime", "julianday", "unixepoch"]
  var nv_index = 0
  while nv_index < now_values.len() {
    let now_ms = now_values[nv_index]
    let base = now_base(now_ms)
    var fn_index = 0
    while fn_index < now_functions.len() {
      let fn_name = now_functions[fn_index]
      let empty_args: List[value.Value] = []
      now_cases += [Case(label: f"now_zero_{fn_name}_{nv_index}", name: fn_name, args: empty_args, now_ms: now_ms, oracle_name: fn_name, oracle_args: base)]
      var rest_index = 0
      while rest_index < now_rests.len() {
        let rest = now_rests[rest_index]
        var native_args: List[value.Value] = [text("now")]
        for item in rest { native_args += [item] }
        var oracle_args = base
        for item in rest { oracle_args += [item] }
        now_cases += [Case(label: f"now_{fn_name}_{nv_index}_{rest_index}", name: fn_name, args: native_args, now_ms: now_ms, oracle_name: fn_name, oracle_args: oracle_args)]
        rest_index += 1
      }
      fn_index += 1
    }
    let args_sub: List[value.Value] = [text("subsec")]
    var sub_oracle = base
    sub_oracle += [text("subsec")]
    now_cases += [Case(label: f"now_subsec_first_{nv_index}", name: "datetime", args: args_sub, now_ms: now_ms, oracle_name: "datetime", oracle_args: sub_oracle)]
    let args_sub2: List[value.Value] = [text("subsecond")]
    now_cases += [Case(label: f"now_subsecond_first_{nv_index}", name: "datetime", args: args_sub2, now_ms: now_ms, oracle_name: "datetime", oracle_args: sub_oracle)]
    let args_units: List[value.Value] = [text("now"), text("subsec")]
    now_cases += [Case(label: f"now_unix_subsec_{nv_index}", name: "unixepoch", args: args_units, now_ms: now_ms, oracle_name: "unixepoch", oracle_args: sub_oracle)]
    let strf_args: List[value.Value] = [text("%Y-%m-%d %H:%M:%f %s")]
    var strf_oracle: List[value.Value] = [text("%Y-%m-%d %H:%M:%f %s")]
    strf_oracle += base
    now_cases += [Case(label: f"now_strftime_{nv_index}", name: "strftime", args: strf_args, now_ms: now_ms, oracle_name: "strftime", oracle_args: strf_oracle)]
    let strf_now_args: List[value.Value] = [text("%Y-%m-%d %H:%M:%S"), text("now")]
    var strf_now_oracle: List[value.Value] = [text("%Y-%m-%d %H:%M:%S")]
    strf_now_oracle += base
    now_cases += [Case(label: f"now_strftime_arg_{nv_index}", name: "strftime", args: strf_now_args, now_ms: now_ms, oracle_name: "strftime", oracle_args: strf_now_oracle)]
    let nul_now = text_bytes([110, 111, 119, 0, 120])
    let nul_args: List[value.Value] = [nul_now]
    now_cases += [Case(label: f"now_nul_{nv_index}", name: "date", args: nul_args, now_ms: now_ms, oracle_name: "date", oracle_args: base)]
    nv_index += 1
  }

  var random_cases: List[Case] = []
  var seed = 20261224
  var random_index = 0
  let random_units = ["second", "minute", "hour", "day", "month", "year", "seconds", "minutes", "hours", "days", "months", "years"]
  let random_bad_units = ["sec", "d", "dayx", "days ", "monthss", "year ", "week", "msec", ""]
  while random_index < 51000 {
    let draw0 = draw_below(seed, 100)
    seed = draw0.state
    let selector = draw0.value
    let function_names = ["date", "time", "datetime", "julianday", "unixepoch"]
    let fn_draw = draw_below(seed, 6)
    seed = fn_draw.state
    var fn_name = function_names[fn_draw.value % 5]
    if fn_draw.value == 5 { fn_name = "strftime" }
    let ts_draw = draw_below(seed, timestamps.len())
    seed = ts_draw.state
    let first = timestamps[ts_draw.value]
    let mod_count = selector % 3
    var random_mods: List[value.Value] = []
    var mi = 0
    while mi < mod_count {
      let kind_draw = draw_below(seed, 100)
      seed = kind_draw.state
      let kind = kind_draw.value
      if kind < 35 {
        let pick = draw_below(seed, modifiers.len())
        seed = pick.state
        random_mods += [modifiers[pick.value]]
      } else if kind < 55 {
        let sign_draw = draw_below(seed, 2)
        seed = sign_draw.state
        let sign = if sign_draw.value == 0 { "+" } else { "-" }
        let mag_draw = draw_below(seed, 5000)
        seed = mag_draw.state
        let whole = mag_draw.value % 100
        let frac_draw = draw_below(seed, 1000)
        seed = frac_draw.state
        let unit_draw = draw_below(seed, random_units.len())
        seed = unit_draw.state
        random_mods += [text(f"{sign}{whole}.{pad3(frac_draw.value)}{random_units[unit_draw.value]}")]
      } else if kind < 62 {
        let sign_draw = draw_below(seed, 3)
        seed = sign_draw.state
        let sign = if sign_draw.value == 0 { "-" } else { "+" }
        let unit_draw = draw_below(seed, random_units.len())
        seed = unit_draw.state
        let whole_draw = draw_below(seed, 300)
        seed = whole_draw.state
        let frac_draw = draw_below(seed, 1000)
        seed = frac_draw.state
        random_mods += [text(f"{sign}{whole_draw.value}.{pad3(frac_draw.value)} {random_units[unit_draw.value]}")]
      } else if kind < 70 {
        let sign_draw = draw_below(seed, 2)
        seed = sign_draw.state
        let sign = if sign_draw.value == 0 { "+" } else { "-" }
        let bad_draw = draw_below(seed, random_bad_units.len())
        seed = bad_draw.state
        let value_draw = draw_below(seed, 100)
        seed = value_draw.state
        random_mods += [text(f"{sign}{value_draw.value}{random_bad_units[bad_draw.value]}")]
      } else if kind < 78 {
        let sign_draw = draw_below(seed, 2)
        seed = sign_draw.state
        let sign = if sign_draw.value == 0 { "+" } else { "-" }
        let h_draw = draw_below(seed, 25)
        seed = h_draw.state
        let m_draw = draw_below(seed, 60)
        seed = m_draw.state
        let s_draw = draw_below(seed, 60)
        seed = s_draw.state
        let ms_draw = draw_below(seed, 1000)
        seed = ms_draw.state
        random_mods += [text(f"{sign}{pad3(h_draw.value).byte_slice(1, 2)}:{pad3(m_draw.value).byte_slice(1, 2)}:{pad3(s_draw.value).byte_slice(1, 2)}.{pad3(ms_draw.value)}")]
      } else if kind < 86 {
        let sign_draw = draw_below(seed, 2)
        seed = sign_draw.state
        let sign = if sign_draw.value == 0 { "+" } else { "-" }
        let y_draw = draw_below(seed, 10000)
        seed = y_draw.state
        let m_draw = draw_below(seed, 13)
        seed = m_draw.state
        let d_draw = draw_below(seed, 32)
        seed = d_draw.state
        let ys = f"{y_draw.value}"
        let ypad = if ys.byte_len() == 1 { "000" + ys } else if ys.byte_len() == 2 { "00" + ys } else if ys.byte_len() == 3 { "0" + ys } else { ys }
        let ms = f"{m_draw.value}"
        let mpad = if ms.byte_len() == 1 { "0" + ms } else { ms }
        let ds = f"{d_draw.value}"
        let dpad = if ds.byte_len() == 1 { "0" + ds } else { ds }
        random_mods += [text(f"{sign}{ypad}-{mpad}-{dpad}")]
      } else if kind < 90 {
        let wd_draw = draw_below(seed, 15)
        seed = wd_draw.state
        let wd = wd_draw.value - 7
        random_mods += [text(f"weekday {wd}")]
      } else if kind < 95 {
        let idx_draw = draw_below(seed, modifiers.len())
        seed = idx_draw.state
        let chosen = modifiers[idx_draw.value]
        match chosen {
          value.SqlText(data) => random_mods += [text_bytes([data.byte_at(0) ?? 43, 49, 32, 100, 97, 121, 120])]
          else => random_mods += [chosen]
        }
      } else {
        let byte_draw = draw_below(seed, 5)
        seed = byte_draw.state
        let length_draw = draw_below(seed, 12)
        seed = length_draw.state
        var codes: List[Int] = []
        var bi = 0
        while bi < length_draw.value {
          let bd = draw_below(seed, 280)
          seed = bd.state
          codes += [bd.value]
          bi += 1
        }
        random_mods += [text_bytes(codes)]
      }
      mi += 1
    }
    if fn_name == "strftime" {
      let fmt_draw = draw_below(seed, formats.len())
      seed = fmt_draw.state
      var sargs: List[value.Value] = [formats[fmt_draw.value], first]
      for mod in random_mods { sargs += [mod] }
      random_cases += [make_case(f"random_{random_index}", "strftime", sargs)]
    } else {
      var cargs: List[value.Value] = [first]
      for mod in random_mods { cargs += [mod] }
      random_cases += [make_case(f"random_{random_index}", fn_name, cargs)]
    }
    random_index += 1
  }

  var totals = Counts(name: "total", comparisons: 0, mismatches: 0)
  let timediff_list = timediff_cases_for(timestamps)
  let limit_list = limit_cases()
  let category_names = ["fixed", "formats", "modifiers", "chains", "now", "random", "timediff", "limits"]
  let categories: List[List[Case]] = [fixed_cases, format_cases, modifier_cases, chain_cases, now_cases, random_cases, timediff_list, limit_list]
  var category_index = 0
  while category_index < categories.len() {
    let counts = run_oracle_cases(db, category_names[category_index], categories[category_index], 8)?
    print f"{counts.name}: comparisons={counts.comparisons} mismatches={counts.mismatches}"
    totals.comparisons += counts.comparisons
    totals.mismatches += counts.mismatches
    category_index += 1
  }
  let date_errs = run_error_cases(db, "errors", date_error_cases(), 12)?
  print f"{date_errs.name}: comparisons={date_errs.comparisons} mismatches={date_errs.mismatches}"
  totals.comparisons += date_errs.comparisons
  totals.mismatches += date_errs.mismatches

  var unsupported_checks = 0
  var unsupported_failures = 0
  var unsupported_cases: List[Case] = [
    make_unsupported_case("localtime", "date", [text("2020-01-01"), text("localtime")]),
    make_unsupported_case("utc", "datetime", [text("2020-01-01 00:00:00"), text("utc")]),
    make_unsupported_case("localtime_upper", "date", [text("2020-01-01"), text("LOCALTIME")]),
    make_unsupported_case("utc_upper", "date", [text("2020-01-01"), text("UTC")]),
    make_unsupported_case("localtime_nul", "date", [text("2020-01-01"), text_bytes([108, 111, 99, 97, 108, 116, 105, 109, 101, 0, 120])]),
    make_unsupported_case("utc_after_start", "date", [text("2020-01-01"), text("start of day"), text("utc")]),
  ]
  var unsupported_index = 0
  while unsupported_index < unsupported_cases.len() {
    let current = unsupported_cases[unsupported_index]
    unsupported_checks += 1
    match native_value(current) {
      Err(failure.DbError.Unsupported {feature, message}) => {
        if feature == "" or message == "" {
          unsupported_failures += 1
          print f"UNSUPPORTED CHECK FAILED {current.label}: empty feature or message"
        }
      }
      Ok(optional) => {
        unsupported_failures += 1
        var shown = "missing"
        match optional {
          null => shown = "missing"
          else => {
            let actual = optional ?? value.SqlNull
            shown = show_value(actual)
          }
        }
        print f"UNSUPPORTED CHECK FAILED {current.label}: returned Ok({shown})"
      }
      Err(error_value) => {
        unsupported_failures += 1
        print f"UNSUPPORTED CHECK FAILED {current.label}: returned {show_error(error_value)}"
      }
    }
    unsupported_index += 1
  }
  print f"unsupported: checks={unsupported_checks} failures={unsupported_failures}"

  let unknown_facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: BASE_NOW)
  var unknown_ok = false
  match date.call("timezone", [], unknown_facts) {
    Ok(optional) => match optional {
      null => unknown_ok = true
      else => ()
    }
    Err(_) => ()
  }
  print f"unknown_function: ok={unknown_ok}"

  let negative_facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: BASE_NOW)
  let neg_args: List[relation.Operand] = [relation.Operand(value: text("2020-01-01"), affinity: value.NoAffinity, collation: null, explicit: false, json: false)]
  var negative_mismatches = 0
  match date.call("date", neg_args, negative_facts) {
    Ok(optional) => match optional {
      null => ()
      else => {
        let actual = optional ?? value.SqlNull
        let deliberately_wrong = text("2020-01-02")
        if !same_value(actual, deliberately_wrong) { negative_mismatches += 1 }
      }
    }
    Err(_) => ()
  }
  print f"negative_control: comparisons=1 mismatches={negative_mismatches}"
  if negative_mismatches != 1 {
    print "NEGATIVE CONTROL FAILED: deliberately wrong expectation was not caught"
    exit 1
  }

  print f"total: comparisons={totals.comparisons} mismatches={totals.mismatches} unsupported_checks={unsupported_checks} unsupported_failures={unsupported_failures}"
  db.close()?
  if totals.comparisons == 0 {
    print "DATE REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if totals.comparisons < 5000 {
    print f"DATE REFERENCE FAILED: only {totals.comparisons} comparisons"
    exit 1
  }
  if totals.mismatches > 0 {
    print "DATE REFERENCE FAILED"
    exit 1
  }
  if unsupported_failures > 0 or !unknown_ok {
    print "DATE REFERENCE FAILED: unsupported or unknown function checks"
    exit 1
  }
  print "DATE REFERENCE PASSED"
  exit 0
}
