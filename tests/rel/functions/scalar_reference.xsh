use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.functions.scalar
use src.rel.value.number
use sqlite

type DbParameter = Union[Int, Float, Str, Bytes, Bool]?
type SqlCell = Union[Int, Float, Str, Bytes]?
type Case = {label: Str, name: Str, args: List[value.Value], collations: List[Int]}
type Built = {expr: Str, params: List[DbParameter]}
type Counts = {name: Str, comparisons: Int, mismatches: Int}
type Draw = {value: Int, state: Int}
type ArgDraw = {args: List[value.Value], state: Int}
type IntDraw = {values: List[Int], state: Int}
type RealDraw = {value: Float, state: Int}
type TextDraw = {text: Str, state: Int}

const BASE_NOW = 1700000000123

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state_in: Int, bound: Int) -> Draw {
  let state = next_random(state_in)
  Draw(value: state % bound, state: state)
}

pure draw_args(state_in: Int, pool: List[value.Value], count: Int) -> ArgDraw {
  var args: List[value.Value] = []
  var state = state_in
  var i = 0
  while i < count {
    let picked = draw_below(state, pool.len())
    state = picked.state
    args += [pool[picked.value]]
    i += 1
  }
  ArgDraw(args: args, state: state)
}

pure draw_ints(state_in: Int, bound: Int, count: Int) -> IntDraw {
  var values: List[Int] = []
  var state = state_in
  var i = 0
  while i < count {
    let picked = draw_below(state, bound)
    state = picked.state
    values += [picked.value]
    i += 1
  }
  IntDraw(values: values, state: state)
}

pure draw_text(state_in: Int, tokens: List[Str], count: Int) -> TextDraw {
  var text = ""
  var state = state_in
  var i = 0
  while i < count {
    let picked = draw_below(state, tokens.len())
    state = picked.state
    text += tokens[picked.value]
    i += 1
  }
  TextDraw(text: text, state: state)
}

pure draw_real(state_in: Int, low: Int, high: Int) -> RealDraw {
  let mantissa = draw_below(state_in, 999999999)
  let exponent = draw_below(mantissa.state, high - low + 1)
  let rendered = f"{mantissa.value + 1}e{exponent.value + low}"
  RealDraw(value: number.parse_real_text(bytes.from_text(rendered)).value, state: exponent.state)
}

pure draw_decimal_real(state_in: Int, digits: Int) -> RealDraw {
  let whole = draw_below(state_in, 100000)
  let fraction = draw_below(whole.state, 1000000000)
  let exponent = draw_below(fraction.state, 2 * digits + 1)
  let sign = draw_below(exponent.state, 2)
  let sign_text = if sign.value == 0 { "" } else { "-" }
  let rendered = f"{sign_text}{whole.value}.{fraction.value}e{exponent.value - digits}"
  RealDraw(value: number.parse_real_text(bytes.from_text(rendered)).value, state: sign.state)
}

pure text(content: Str) -> value.Value {
  value.SqlText(bytes.from_text(content))
}

pure text_bytes(codes: List[Int]) -> value.Value {
  value.SqlText(bytes.from_ints(codes) ?? b"")
}

pure blob(content: Str) -> value.Value {
  value.SqlBlob(bytes.from_text(content))
}

pure blob_bytes(codes: List[Int]) -> value.Value {
  value.SqlBlob(bytes.from_ints(codes) ?? b"")
}

pure real_from(content: Str) -> Float {
  number.parse_real_text(bytes.from_text(content)).value
}

pure hex_digit(code: Int) -> Int {
  if code >= 48 and code <= 57 { return code - 48 }
  if code >= 97 and code <= 102 { return code - 87 }
  if code >= 65 and code <= 70 { return code - 55 }
  0
}

pure decode_hex(encoded: Str) -> Bytes {
  var result: List[Int] = []
  var i = 0
  let n = encoded.byte_len()
  while i + 1 < n {
    let high = hex_digit(encoded.byte_at(i) ?? 0)
    let low = hex_digit(encoded.byte_at(i + 1) ?? 0)
    result += [high * 16 + low]
    i += 2
  }
  bytes.from_ints(result) ?? b""
}

pure cell_string(cell: SqlCell) -> Str {
  let dynamic: Any = cell
  if dynamic is Str { return dynamic }
  ""
}

pure cell_int(cell: SqlCell) -> Int {
  if cell == null { return 0 }
  let dynamic: Any = cell
  if dynamic is Int { return dynamic }
  0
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
      let bits = (bytes.pack_float(real_value, "binary64", "big") ?? b"").hex()
      f"REAL:{bits}"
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

pure native_error_message(error_value: failure.DbError) -> Str {
  match error_value {
    failure.DbError.Sql {message} => message
    failure.DbError.TooBig {message} => message
    failure.DbError.ResourceLimit {message} => message
    else => "unclassified"
  }
}

pure base_facts() -> relation.Facts {
  relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: BASE_NOW)
}

pure make_case(label: Str, name: Str, args: List[value.Value]) -> Case {
  Case(label: label, name: name, args: args, collations: [])
}

pure make_coll_case(label: Str, name: Str, args: List[value.Value], collations: List[Int]) -> Case {
  Case(label: label, name: name, args: args, collations: collations)
}

proc native_value(current: Case) -> Result[value.Value?, failure.DbError] {
  var operands: List[relation.Operand] = []
  var i = 0
  while i < current.args.len() {
    let code = if i < current.collations.len() { current.collations[i] } else { 0 }
    var collation: value.Collation? = null
    if code == 1 { collation = value.Binary }
    if code == 2 { collation = value.NoCase }
    if code == 3 { collation = value.RTrim }
    operands += [relation.Operand(value: current.args[i], affinity: value.NoAffinity, collation: collation, explicit: code != 0, json: false)]
    i += 1
  }
  scalar.call(current.name, operands, base_facts())
}

pure arg_expr(item: value.Value) -> Built {
  match item {
    value.SqlNull => Built(expr: "NULL", params: [])
    value.SqlInt(integer) => Built(expr: "?", params: [integer])
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) { return Built(expr: "NULL", params: []) }
      let packed = bytes.pack_float(real_value, "binary64", "big") ?? b""
      var bits = 0
      var bit_index = 0
      while bit_index < 8 {
        bits = bits.word_shl(8).word_or(packed.byte_at(bit_index) ?? 0)
        bit_index += 1
      }
      let exponent_field = bits.word_shr(52).word_and(2047)
      if exponent_field == 2047 {
        if real_value < 0.0 { return Built(expr: "(-1e400)", params: []) }
        return Built(expr: "(1e400)", params: [])
      }
      Built(expr: "?", params: [real_value])
    }
    value.SqlText(data) => Built(expr: f"CAST(X'{data.hex()}' AS TEXT)", params: [])
    value.SqlBlob(data) => Built(expr: f"X'{data.hex()}'", params: [])
  }
}

pure wrap_collation(built: Built, code: Int) -> Built {
  if code == 0 { return built }
  let name = if code == 2 { "NOCASE" } else if code == 3 { "RTRIM" } else { "BINARY" }
  var params: List[DbParameter] = []
  for p in built.params { params += [p] }
  Built(expr: f"({built.expr} COLLATE {name})", params: params)
}

pure call_expr(name: Str, args: List[value.Value], collations: List[Int]) -> Built {
  var parts: List[Str] = []
  var params: List[DbParameter] = []
  var i = 0
  while i < args.len() {
    let code = if i < collations.len() { collations[i] } else { 0 }
    let built = wrap_collation(arg_expr(args[i]), code)
    parts += [built.expr]
    for parameter in built.params { params += [parameter] }
    i += 1
  }
  let joined = parts.join(", ")
  Built(expr: f"{name}({joined})", params: params)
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
    let flag = cell_int(row[4])
    if flag == 1 { return value.SqlReal(real_from("1e400")) }
    if flag == -1 { return value.SqlReal(real_from("-1e400")) }
    let dynamic: Any = row[2]
    if dynamic is Float { return value.SqlReal(dynamic) }
    return value.SqlNull
  }
  let data = decode_hex(cell_string(row[3]))
  if kind == "text" { return value.SqlText(data) }
  if kind == "blob" { return value.SqlBlob(data) }
  value.SqlNull
}

proc run_oracle_cases(db, name: Str, cases: List[Case], report_limit: Int) -> Result[Counts] {
  var mismatches = 0
  var comparisons = 0
  var reported = 0
  var start = 0
  let total = cases.len()
  let batch = 100
  while start < total {
    let end = if start + batch < total { start + batch } else { total }
    var rows: List[Str] = []
    var params: List[DbParameter] = []
    var i = start
    while i < end {
      let current = cases[i]
      let built = call_expr(current.name, current.args, current.collations)
      for parameter in built.params { params += [parameter] }
      rows += [f"({i - start}, {built.expr})"]
      i += 1
    }
    let sql = "WITH batch(id, e) AS (VALUES " + rows.join(", ") + ") SELECT id, typeof(e), CASE typeof(e) WHEN 'integer' THEN e WHEN 'real' THEN CASE WHEN e > 1.7976931348623157e308 OR e < -1.7976931348623157e308 THEN NULL ELSE e END ELSE NULL END, CASE typeof(e) WHEN 'integer' THEN '' WHEN 'text' THEN lower(hex(CAST(e AS BLOB))) WHEN 'blob' THEN lower(hex(e)) ELSE '' END, CASE WHEN typeof(e) = 'real' AND e > 1.7976931348623157e308 THEN 1 WHEN typeof(e) = 'real' AND e < -1.7976931348623157e308 THEN -1 ELSE 0 END FROM batch ORDER BY id"
    let out = db.query(sql, params)?
    if out.rows.len() != end - start {
      print f"ORACLE ROW COUNT {name}: expected {end - start} got {out.rows.len()}"
      mismatches += end - start
    } else {
      var row_index = 0
      while row_index < out.rows.len() {
        let current = cases[start + row_index]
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
              print f"MISMATCH {name} {current.label} {current.name} [{show_args(current.args)}]: native error {native_error_message(error_value)} sqlite={show_value(oracle_value)}"
            }
          }
        }
        row_index += 1
      }
    }
    start = end
  }
  Ok(Counts(name: name, comparisons: comparisons, mismatches: mismatches))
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
    let built = call_expr(current.name, current.args, current.collations)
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
      }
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
          }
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

pure cur_collations() -> List[Int] { [] }

pure single_case_values(inf_pos: Float, inf_neg: Float) -> List[value.Value] {
  var values: List[value.Value] = [
    value.SqlNull,
    value.SqlInt(0),
    value.SqlInt(1),
    value.SqlInt(-1),
    value.SqlInt(7),
    value.SqlInt(-7),
    value.SqlInt(127),
    value.SqlInt(128),
    value.SqlInt(255),
    value.SqlInt(256),
    value.SqlInt(2047),
    value.SqlInt(2048),
    value.SqlInt(65535),
    value.SqlInt(1114111),
    value.SqlInt(1114112),
    value.SqlInt(1000000),
    value.SqlInt(2147483647),
    value.SqlInt(-2147483648),
    value.SqlInt(4294967295),
    value.SqlInt(4294967296),
    value.SqlInt(9007199254740991),
    value.SqlInt(9007199254740992),
    value.SqlInt(9223372036854775807),
    value.SqlInt(-9223372036854775807),
    value.SqlInt(-9223372036854775807 - 1),
    value.SqlReal(0.0),
    value.SqlReal(-0.0),
    value.SqlReal(1.0),
    value.SqlReal(-1.0),
    value.SqlReal(0.5),
    value.SqlReal(-0.5),
    value.SqlReal(1.5),
    value.SqlReal(-1.5),
    value.SqlReal(2.5),
    value.SqlReal(0.1),
    value.SqlReal(-0.1),
    value.SqlReal(1.25),
    value.SqlReal(1.35),
    value.SqlReal(2.675),
    value.SqlReal(123.456),
    value.SqlReal(1e-300),
    value.SqlReal(real_from("5e-324")),
    value.SqlReal(real_from("2.2250738585072014e-308")),
    value.SqlReal(1e100),
    value.SqlReal(-1e100),
    value.SqlReal(1e300),
    value.SqlReal(-1e300),
    value.SqlReal(real_from("1.7976931348623157e308")),
    value.SqlReal(real_from("-1.7976931348623157e308")),
    value.SqlReal(inf_pos),
    value.SqlReal(inf_neg),
    text(""),
    text("a"),
    text("abc"),
    text("ABC"),
    text("AbC123"),
    text("abcdef"),
    text("123"),
    text("-45"),
    text("12abc"),
    text(" -12 "),
    text("12.5"),
    text("1.5"),
    text("0"),
    text("-0"),
    text("9223372036854775808"),
    text("a b"),
    text("it's"),
    text("NULL"),
    text("  a  "),
    text("aaa"),
    text("abcabc"),
    text("é"),
    text("É"),
    text("🦀"),
    text("aéb"),
    text("3.54.1"),
    text_bytes([97, 0, 98]),
    text_bytes([0]),
    text_bytes([195]),
    text_bytes([128]),
    text_bytes([128, 128]),
    text_bytes([255]),
    text_bytes([254, 97]),
    text_bytes([195, 169]),
    blob(""),
    blob("abc"),
    blob("ABC"),
    blob(" "),
    blob_bytes([0]),
    blob_bytes([0, 1, 2]),
    blob_bytes([255]),
    blob_bytes([195, 169]),
    blob_bytes([97, 0, 98]),
    blob_bytes([80, 0, 0, 81]),
  ]
  values
}

pure fixed_cases() -> List[Case] {
  let inf_pos = real_from("1e400")
  let inf_neg = real_from("-1e400")
  var cases: List[Case] = []
  cases += [
    make_case("abs_null", "abs", [value.SqlNull]),
    make_case("abs_zero", "abs", [value.SqlInt(0)]),
    make_case("abs_neg_zero", "abs", [value.SqlReal(-0.0)]),
    make_case("abs_pos", "abs", [value.SqlInt(7)]),
    make_case("abs_neg", "abs", [value.SqlInt(-7)]),
    make_case("abs_real", "abs", [value.SqlReal(2.5)]),
    make_case("abs_neg_real", "abs", [value.SqlReal(-5.5)]),
    make_case("abs_text", "abs", [text("abc")]),
    make_case("abs_blob", "abs", [blob_bytes([0])]),
    make_case("abs_text_math", "abs", [text("-12.5")]),
    make_case("abs_text_prefix", "abs", [text("12abc")]),
    make_case("abs_text_empty", "abs", [text("")]),
    make_case("abs_max", "abs", [value.SqlInt(9223372036854775807)]),
    make_case("abs_neg_max", "abs", [value.SqlInt(-9223372036854775807)]),
    make_case("abs_text_min", "abs", [text("-9223372036854775808")]),
    make_case("abs_large_real", "abs", [value.SqlReal(1e308)]),
    make_case("abs_neg_large_real", "abs", [value.SqlReal(-1e308)]),
    make_case("abs_inf", "abs", [value.SqlReal(inf_pos)]),
    make_case("abs_neg_inf", "abs", [value.SqlReal(inf_neg)]),
    make_case("char_empty", "char", []),
    make_case("char_abc", "char", [value.SqlInt(65), value.SqlInt(66), value.SqlInt(67)]),
    make_case("char_zero", "char", [value.SqlInt(0)]),
    make_case("char_latin", "char", [value.SqlInt(232), value.SqlInt(233)]),
    make_case("char_max", "char", [value.SqlInt(1114111)]),
    make_case("char_beyond", "char", [value.SqlInt(1114112), value.SqlInt(-1), value.SqlInt(1234567)]),
    make_case("char_emoji", "char", [value.SqlInt(128512)]),
    make_case("char_null", "char", [value.SqlNull]),
    make_case("char_text", "char", [text("65")]),
    make_case("char_bad_text", "char", [text("abc")]),
    make_case("char_real", "char", [value.SqlReal(65.9)]),
    make_case("char_blob", "char", [blob_bytes([65])]),
    make_case("char_max_int", "char", [value.SqlInt(9223372036854775807)]),
    make_case("char_min_int", "char", [value.SqlInt(-9223372036854775807 - 1)]),
    make_case("char_surrogate", "char", [value.SqlInt(55296), value.SqlInt(57343)]),
    make_case("char_edges", "char", [value.SqlInt(127), value.SqlInt(128), value.SqlInt(2047), value.SqlInt(2048), value.SqlInt(65535), value.SqlInt(65536)]),
    make_case("coalesce_nulls", "coalesce", [value.SqlNull, value.SqlNull]),
    make_case("coalesce_zero", "coalesce", [value.SqlNull, value.SqlInt(0)]),
    make_case("coalesce_first", "coalesce", [value.SqlInt(0), value.SqlInt(-1)]),
    make_case("coalesce_empty_text", "coalesce", [value.SqlNull, text("")]),
    make_case("coalesce_blob", "coalesce", [value.SqlNull, blob_bytes([0, 255])]),
    make_case("coalesce_max", "coalesce", [value.SqlNull, value.SqlNull, value.SqlInt(9223372036854775807)]),
    make_case("coalesce_min", "coalesce", [value.SqlNull, value.SqlInt(-9223372036854775807 - 1)]),
    make_case("coalesce_real", "coalesce", [value.SqlNull, value.SqlReal(1.5)]),
    make_case("coalesce_large_real", "coalesce", [value.SqlNull, value.SqlReal(1e308)]),
    make_case("ifnull_null", "ifnull", [value.SqlNull, value.SqlNull]),
    make_case("ifnull_first", "ifnull", [value.SqlInt(1), value.SqlInt(2)]),
    make_case("ifnull_second", "ifnull", [value.SqlNull, text("a")]),
    make_case("hex_null", "hex", [value.SqlNull]),
    make_case("hex_empty_text", "hex", [text("")]),
    make_case("hex_text", "hex", [text("abc")]),
    make_case("hex_blob", "hex", [blob_bytes([0, 255])]),
    make_case("hex_empty_blob", "hex", [blob("")]),
    make_case("hex_zero", "hex", [value.SqlInt(0)]),
    make_case("hex_15", "hex", [value.SqlInt(15)]),
    make_case("hex_neg", "hex", [value.SqlInt(-1)]),
    make_case("hex_real", "hex", [value.SqlReal(1.5)]),
    make_case("hex_large_real", "hex", [value.SqlReal(1e100)]),
    make_case("hex_max_int", "hex", [value.SqlInt(9223372036854775807)]),
    make_case("hex_min_int", "hex", [value.SqlInt(-9223372036854775807 - 1)]),
    make_case("hex_inf", "hex", [value.SqlReal(inf_pos)]),
    make_case("hex_neg_inf", "hex", [value.SqlReal(inf_neg)]),
    make_case("hex_unicode", "hex", [text("é")]),
    make_case("hex_invalid_text", "hex", [text_bytes([128, 128])]),
    make_case("instr_basic", "instr", [text("abc"), text("b")]),
    make_case("instr_empty_needle", "instr", [text("abc"), text("")]),
    make_case("instr_empty_both", "instr", [text(""), text("")]),
    make_case("instr_missing", "instr", [text("abc"), text("z")]),
    make_case("instr_overlap", "instr", [text("abcabc"), text("bc")]),
    make_case("instr_unicode_hay", "instr", [text_bytes([195, 169, 120]), text_bytes([195, 169])]),
    make_case("instr_unicode_needle", "instr", [text_bytes([195, 169, 195, 169]), text_bytes([195, 169])]),
    make_case("instr_emoji", "instr", [text("🦀x"), text("x")]),
    make_case("instr_null_hay", "instr", [value.SqlNull, text("a")]),
    make_case("instr_null_needle", "instr", [text("a"), value.SqlNull]),
    make_case("instr_ints", "instr", [value.SqlInt(123), value.SqlInt(2)]),
    make_case("instr_text_blob", "instr", [text("abc"), blob_bytes([98])]),
    make_case("instr_blobs", "instr", [blob_bytes([1, 2, 3]), blob_bytes([2])]),
    make_case("instr_blob_text", "instr", [blob_bytes([1, 2, 3]), text("02")]),
    make_case("instr_nul", "instr", [text_bytes([97, 0, 98]), text("b")]),
    make_case("instr_empty_blob_needle", "instr", [blob_bytes([1, 2]), blob("")]),
    make_case("length_empty", "length", [text("")]),
    make_case("length_text", "length", [text("abc")]),
    make_case("length_unicode", "length", [text("é")]),
    make_case("length_emoji", "length", [text("🦀")]),
    make_case("length_blob", "length", [blob_bytes([0, 255])]),
    make_case("length_nul_text", "length", [text_bytes([0])]),
    make_case("length_nul_pair", "length", [text_bytes([97, 0, 98])]),
    make_case("length_invalid", "length", [text_bytes([128, 128])]),
    make_case("length_invalid_lead", "length", [text_bytes([254, 97])]),
    make_case("length_int", "length", [value.SqlInt(123)]),
    make_case("length_neg_int", "length", [value.SqlInt(-45)]),
    make_case("length_real", "length", [value.SqlReal(1.5)]),
    make_case("length_empty_blob", "length", [blob("")]),
    make_case("length_large_real", "length", [value.SqlReal(1e100)]),
    make_case("length_min_int", "length", [value.SqlInt(-9223372036854775807 - 1)]),
    make_case("length_max_int", "length", [value.SqlInt(9223372036854775807)]),
    make_case("octet_length_empty", "octet_length", [text("")]),
    make_case("octet_length_text", "octet_length", [text("abc")]),
    make_case("octet_length_unicode", "octet_length", [text("é")]),
    make_case("octet_length_emoji", "octet_length", [text("🦀")]),
    make_case("octet_length_blob", "octet_length", [blob_bytes([0, 255])]),
    make_case("octet_length_nul_text", "octet_length", [text_bytes([0])]),
    make_case("octet_length_int", "octet_length", [value.SqlInt(-45)]),
    make_case("octet_length_real", "octet_length", [value.SqlReal(1.5)]),
    make_case("octet_length_min_int", "octet_length", [value.SqlInt(-9223372036854775807 - 1)]),
    make_case("octet_length_max_int", "octet_length", [value.SqlInt(9223372036854775807)]),
    make_case("octet_length_null", "octet_length", [value.SqlNull]),
    make_case("lower_upper_text", "lower", [text("ABC")]),
    make_case("lower_mixed", "lower", [text("AbC123")]),
    make_case("lower_empty", "lower", [text("")]),
    make_case("lower_int", "lower", [value.SqlInt(123)]),
    make_case("lower_real", "lower", [value.SqlReal(1.5)]),
    make_case("lower_neg_zero", "lower", [value.SqlReal(-0.0)]),
    make_case("lower_unicode", "lower", [text_bytes([195, 137])]),
    make_case("lower_blob_ascii", "lower", [blob_bytes([65])]),
    make_case("lower_invalid", "lower", [text_bytes([128, 128, 65])]),
    make_case("upper_ascii", "upper", [text("aBcDeFé")]),
    make_case("upper_blob", "upper", [blob_bytes([97, 98, 122])]),
    make_case("upper_invalid", "upper", [text_bytes([128, 128, 97])]),
    make_case("upper_null", "upper", [value.SqlNull]),
    make_case("nullif_equal", "nullif", [value.SqlInt(1), value.SqlInt(1)]),
    make_case("nullif_diff", "nullif", [value.SqlInt(1), value.SqlInt(2)]),
    make_case("nullif_int_real", "nullif", [value.SqlInt(1), value.SqlReal(1.0)]),
    make_case("nullif_null_first", "nullif", [value.SqlNull, value.SqlInt(1)]),
    make_case("nullif_null_second", "nullif", [value.SqlInt(1), value.SqlNull]),
    make_case("nullif_text", "nullif", [text("a"), text("a")]),
    make_case("nullif_case", "nullif", [text("a"), text("A")]),
    make_case("nullif_empty", "nullif", [text(""), text("")]),
    make_case("nullif_zero_neg_zero", "nullif", [value.SqlInt(0), value.SqlInt(0)]),
    make_case("nullif_text_int", "nullif", [text("0"), value.SqlInt(0)]),
    make_case("nullif_int_text", "nullif", [value.SqlInt(0), text("abc")]),
    make_case("nullif_blobs", "nullif", [blob_bytes([0]), blob_bytes([0])]),
    make_case("nullif_text_zero", "nullif", [text("abc"), value.SqlInt(0)]),
    make_case("nullif_unicode_equal", "nullif", [text("é"), text("é")]),
    make_case("nullif_emoji_equal", "nullif", [text("🦀"), text("🦀")]),
    make_case("nullif_extremes", "nullif", [value.SqlInt(9223372036854775807), value.SqlInt(-9223372036854775807 - 1)]),
    make_case("nullif_extremes_same", "nullif", [value.SqlInt(9223372036854775807), value.SqlInt(9223372036854775807)]),
    make_coll_case("nullif_nocase", "nullif", [text("a"), text("A")], [2, 2]),
    make_coll_case("nullif_nocase_second", "nullif", [text("a"), text("A")], [0, 2]),
    make_coll_case("nullif_rtrim", "nullif", [text("a  "), text("a")], [3, 0]),
    make_case("quote_null", "quote", [value.SqlNull]),
    make_case("quote_empty", "quote", [text("")]),
    make_case("quote_zero", "quote", [value.SqlInt(0)]),
    make_case("quote_neg", "quote", [value.SqlInt(-1)]),
    make_case("quote_real", "quote", [value.SqlReal(1.5)]),
    make_case("quote_neg_zero", "quote", [value.SqlReal(-0.0)]),
    make_case("quote_large_real", "quote", [value.SqlReal(1e100)]),
    make_case("quote_large_real2", "quote", [value.SqlReal(1e308)]),
    make_case("quote_inf", "quote", [value.SqlReal(inf_pos)]),
    make_case("quote_neg_inf", "quote", [value.SqlReal(inf_neg)]),
    make_case("quote_apostrophe", "quote", [text("it's")]),
    make_case("quote_space", "quote", [text("a b")]),
    make_case("quote_null_text", "quote", [text("NULL")]),
    make_case("quote_blob", "quote", [blob_bytes([0, 255])]),
    make_case("quote_empty_blob", "quote", [blob("")]),
    make_case("quote_max_int", "quote", [value.SqlInt(9223372036854775807)]),
    make_case("quote_min_int", "quote", [value.SqlInt(-9223372036854775807 - 1)]),
    make_case("quote_real2", "quote", [value.SqlReal(1.25)]),
    make_case("quote_nul_text", "quote", [text_bytes([97, 0, 98])]),
    make_case("quote_unicode", "quote", [text("é")]),
    make_case("quote_emoji", "quote", [text("🦀")]),
    make_case("quote_newline", "quote", [text("a\nb")]),
    make_case("quote_invalid_text", "quote", [text_bytes([128, 128])]),
    make_case("replace_basic", "replace", [text("abc"), text("b"), text("X")]),
    make_case("replace_empty_replacement", "replace", [text("aaa"), text("a"), text("")]),
    make_case("replace_empty_pattern", "replace", [text("abc"), text(""), text("x")]),
    make_case("replace_missing", "replace", [text("abc"), text("z"), text("x")]),
    make_case("replace_empty_input", "replace", [text(""), text("a"), text("b")]),
    make_case("replace_null_replacement", "replace", [text("abc"), text("b"), value.SqlNull]),
    make_case("replace_empty_pattern_null", "replace", [text("abc"), text(""), value.SqlNull]),
    make_case("replace_null_input", "replace", [value.SqlNull, text("a"), text("b")]),
    make_case("replace_null_pattern", "replace", [text("abc"), value.SqlNull, text("x")]),
    make_case("replace_int", "replace", [value.SqlInt(12321), text("2"), text("9")]),
    make_case("replace_real", "replace", [value.SqlReal(1.5), text("."), text("-")]),
    make_case("replace_overlap", "replace", [text("aaa"), text("aa"), text("b")]),
    make_case("replace_unicode", "replace", [text_bytes([195, 169, 120, 195, 169]), text("é"), text("e")]),
    make_case("replace_blob", "replace", [blob_bytes([32, 32]), text("20"), text("")]),
    make_case("replace_nul_input", "replace", [text_bytes([97, 0, 98]), text("b"), text("c")]),
    make_case("replace_nul_pattern", "replace", [text_bytes([97, 0, 98]), text_bytes([0]), text("c")]),
    make_case("replace_whole", "replace", [text("abc"), text("abc"), text("")]),
    make_case("replace_consecutive", "replace", [text("aaaa"), text("aa"), text("b")]),
    make_case("replace_consecutive2", "replace", [text("aa"), text("a"), text("aa")]),
    make_case("replace_overlap_tail", "replace", [text("ababa"), text("aba"), text("X")]),
    make_case("replace_leading_run", "replace", [text("aaba"), text("a"), text("c")]),
    make_case("replace_mixed_runs", "replace", [text("aabaaab"), text("a"), text("z")]),
    make_case("replace_pattern_with_nul", "replace", [text_bytes([97, 0, 98]), text_bytes([97, 0]), text("X")]),
    make_case("round_whole", "round", [value.SqlReal(1.5)]),
    make_case("round_2_5", "round", [value.SqlReal(2.5)]),
    make_case("round_neg_1_5", "round", [value.SqlReal(-1.5)]),
    make_case("round_neg_2_5", "round", [value.SqlReal(-2.5)]),
    make_case("round_half", "round", [value.SqlReal(0.5)]),
    make_case("round_neg_half", "round", [value.SqlReal(-0.5)]),
    make_case("round_neg_0_4", "round", [value.SqlReal(-0.4)]),
    make_case("round_real", "round", [value.SqlReal(1.2345), value.SqlInt(2)]),
    make_case("round_zero_prec", "round", [value.SqlReal(1.2345), value.SqlInt(0)]),
    make_case("round_30", "round", [value.SqlReal(1.2345), value.SqlInt(30)]),
    make_case("round_31", "round", [value.SqlReal(1.2345), value.SqlInt(31)]),
    make_case("round_neg_prec", "round", [value.SqlReal(1.2345), value.SqlInt(-1)]),
    make_case("round_null_prec", "round", [value.SqlReal(1.2345), value.SqlNull]),
    make_case("round_text", "round", [text("abc")]),
    make_case("round_text_number", "round", [text("12.5")]),
    make_case("round_blob_number", "round", [blob_bytes([49, 50])]),
    make_case("round_large", "round", [value.SqlReal(1e300)]),
    make_case("round_neg_large", "round", [value.SqlReal(-1e300), value.SqlInt(2)]),
    make_case("round_inf", "round", [value.SqlReal(inf_pos)]),
    make_case("round_neg_inf", "round", [value.SqlReal(inf_neg)]),
    make_case("round_int", "round", [value.SqlInt(1234567890123456789)]),
    make_case("round_int_real", "round", [value.SqlInt(2), value.SqlInt(1)]),
    make_case("round_neg_zero", "round", [value.SqlReal(-0.0)]),
    make_case("round_neg_zero_prec", "round", [value.SqlReal(-0.0), value.SqlInt(2)]),
    make_case("round_neg_tiny", "round", [value.SqlReal(-0.001), value.SqlInt(2)]),
    make_case("round_neg_tiny_3", "round", [value.SqlReal(-0.001), value.SqlInt(3)]),
    make_case("round_prec_text", "round", [value.SqlReal(1.5), text("2")]),
    make_case("round_prec_blob", "round", [value.SqlReal(1.5), blob_bytes([50])]),
    make_case("round_1_25", "round", [value.SqlReal(1.25), value.SqlInt(1)]),
    make_case("round_1_35", "round", [value.SqlReal(1.35), value.SqlInt(1)]),
    make_case("round_1_15", "round", [value.SqlReal(1.15), value.SqlInt(1)]),
    make_case("round_2_675", "round", [value.SqlReal(2.675), value.SqlInt(2)]),
    make_case("round_1_005", "round", [value.SqlReal(1.005), value.SqlInt(2)]),
    make_case("round_0_125", "round", [value.SqlReal(0.125), value.SqlInt(2)]),
    make_case("round_0_135", "round", [value.SqlReal(0.135), value.SqlInt(2)]),
    make_case("round_large_int", "round", [value.SqlReal(9223372036854775807.0), value.SqlInt(2)]),
    make_case("round_2p52", "round", [value.SqlReal(4503599627370496.0), value.SqlInt(2)]),
    make_case("round_2p52_minus", "round", [value.SqlReal(-4503599627370496.0), value.SqlInt(2)]),
    make_case("round_2p52_half", "round", [value.SqlReal(4503599627370495.5), value.SqlInt(2)]),
    make_case("round_2p52_half0", "round", [value.SqlReal(4503599627370495.5), value.SqlInt(0)]),
    make_case("round_1e15", "round", [value.SqlReal(1e15), value.SqlInt(2)]),
    make_case("round_1e16", "round", [value.SqlReal(1e16), value.SqlInt(2)]),
    make_case("round_1_0000000000000002_15", "round", [value.SqlReal(1.0000000000000002), value.SqlInt(15)]),
    make_case("round_1_0000000000000002_16", "round", [value.SqlReal(1.0000000000000002), value.SqlInt(16)]),
    make_case("round_1_0000000000000002_17", "round", [value.SqlReal(1.0000000000000002), value.SqlInt(17)]),
    make_case("round_1_2345678901234567", "round", [value.SqlReal(1.2345678901234567), value.SqlInt(16)]),
    make_case("round_1_2345678901234567_17", "round", [value.SqlReal(1.2345678901234567), value.SqlInt(17)]),
    make_case("round_1_2345678901234567_18", "round", [value.SqlReal(1.2345678901234567), value.SqlInt(18)]),
    make_case("round_0_1_16", "round", [value.SqlReal(0.1), value.SqlInt(16)]),
    make_case("round_0_1_17", "round", [value.SqlReal(0.1), value.SqlInt(17)]),
    make_case("round_0_1_20", "round", [value.SqlReal(0.1), value.SqlInt(20)]),
    make_case("round_subnormal", "round", [value.SqlReal(real_from("5e-324")), value.SqlInt(30)]),
    make_case("round_min_normal", "round", [value.SqlReal(real_from("2.2250738585072014e-308")), value.SqlInt(30)]),
    make_case("round_max_finite", "round", [value.SqlReal(real_from("1.7976931348623157e308")), value.SqlInt(2)]),
    make_case("substr_basic1", "substr", [text("abcdef"), value.SqlInt(2)]),
    make_case("substr_basic2", "substr", [text("abcdef"), value.SqlInt(2), value.SqlInt(3)]),
    make_case("substr_neg", "substr", [text("abcdef"), value.SqlInt(-2)]),
    make_case("substr_zero", "substr", [text("abcdef"), value.SqlInt(0), value.SqlInt(3)]),
    make_case("substr_neg_len", "substr", [text("abcdef"), value.SqlInt(-3), value.SqlInt(2)]),
    make_case("substr_beyond", "substr", [text("abcdef"), value.SqlInt(10)]),
    make_case("substr_empty", "substr", [text(""), value.SqlInt(1), value.SqlInt(3)]),
    make_case("substr_null", "substr", [value.SqlNull, value.SqlInt(1)]),
    make_case("substr_zero_len", "substr", [text("abcdef"), value.SqlInt(1), value.SqlInt(0)]),
    make_case("substr_neg_p2", "substr", [text("abcdef"), value.SqlInt(1), value.SqlInt(-1)]),
    make_case("substr_neg_p2b", "substr", [text("abcdef"), value.SqlInt(3), value.SqlInt(-1)]),
    make_case("substr_neg_start", "substr", [text("abcdef"), value.SqlInt(-10), value.SqlInt(3)]),
    make_case("substr_long", "substr", [text("abcdef"), value.SqlInt(2), value.SqlInt(100)]),
    make_case("substr_int", "substr", [value.SqlInt(12345), value.SqlInt(2), value.SqlInt(2)]),
    make_case("substr_blob_neg", "substr", [blob_bytes([1, 2, 3]), value.SqlInt(-2)]),
    make_case("substr_blob_zero", "substr", [blob_bytes([1, 2, 3]), value.SqlInt(0)]),
    make_case("substr_blob_one", "substr", [blob_bytes([1, 2, 3]), value.SqlInt(2), value.SqlInt(1)]),
    make_case("substr_blob_empty", "substr", [blob(""), value.SqlInt(1)]),
    make_case("substr_blob_empty2", "substr", [blob(""), value.SqlInt(1), value.SqlInt(2)]),
    make_case("substr_blob_nine", "substr", [blob_bytes([1, 2, 3]), value.SqlInt(9)]),
    make_case("substr_blob_zero_len", "substr", [blob_bytes([1, 2, 3]), value.SqlInt(1), value.SqlInt(0)]),
    make_case("substr_unicode1", "substr", [text_bytes([195, 169, 97, 98, 99]), value.SqlInt(1), value.SqlInt(1)]),
    make_case("substr_unicode2", "substr", [text_bytes([195, 169, 97, 98, 99]), value.SqlInt(2), value.SqlInt(1)]),
    make_case("substr_emoji", "substr", [text("🦀x"), value.SqlInt(2), value.SqlInt(1)]),
    make_case("substr_max", "substr", [text("abcdef"), value.SqlInt(9223372036854775807)]),
    make_case("substr_min", "substr", [text("abcdef"), value.SqlInt(-9223372036854775807 - 1)]),
    make_case("substr_min_len", "substr", [text("abcdef"), value.SqlInt(1), value.SqlInt(-9223372036854775807 - 1)]),
    make_case("substr_max_both", "substr", [text("abcdef"), value.SqlInt(9223372036854775807), value.SqlInt(9223372036854775807)]),
    make_case("substr_min_blob", "substr", [blob_bytes([1, 2, 3]), value.SqlInt(-9223372036854775807 - 1)]),
    make_case("substr_text_pos", "substr", [text("abcdef"), text("2"), text("3")]),
    make_case("substr_real_pos", "substr", [value.SqlInt(678), value.SqlReal(1.9), value.SqlReal(2.9)]),
    make_case("substr_null_pos", "substr", [text("abc"), value.SqlNull]),
    make_case("substr_null_len", "substr", [text("abc"), value.SqlInt(1), value.SqlNull]),
    make_case("substr_nul_text", "substr", [text_bytes([97, 0, 98]), value.SqlInt(1)]),
    make_case("substr_nul_text2", "substr", [text_bytes([97, 0, 98]), value.SqlInt(2)]),
    make_case("substr_nul_text_neg", "substr", [text_bytes([97, 0, 98]), value.SqlInt(-1)]),
    make_case("substr_invalid_lead", "substr", [text_bytes([128, 61, 98]), value.SqlInt(2)]),
    make_case("substring_basic", "substring", [text("abcdef"), value.SqlInt(2), value.SqlInt(3)]),
    make_case("substring_neg", "substring", [text("abcdef"), value.SqlInt(-2)]),
    make_case("substring_zero", "substring", [text("abcdef"), value.SqlInt(0), value.SqlInt(3)]),
    make_case("substring_null", "substring", [value.SqlNull, value.SqlInt(1)]),
    make_case("substring_blob", "substring", [blob_bytes([1, 2, 3]), value.SqlInt(2)]),
    make_case("substring_int", "substring", [value.SqlInt(12345), value.SqlInt(2), value.SqlInt(2)]),
    make_case("substring_neg_len", "substring", [text("abcdef"), value.SqlInt(1), value.SqlInt(-1)]),
    make_case("substring_min", "substring", [text("abcdef"), value.SqlInt(-9223372036854775807 - 1)]),
    make_case("trim_default", "trim", [text("  a  ")]),
    make_case("trim_chars", "trim", [text("xxaxx"), text("x")]),
    make_case("trim_charset", "trim", [text("xyaxy"), text("xy")]),
    make_case("trim_empty_charset", "trim", [text("xyaxy"), text("")]),
    make_case("trim_null_charset", "trim", [text("abc"), value.SqlNull]),
    make_case("trim_int", "trim", [value.SqlInt(123), text("2")]),
    make_case("trim_unicode", "trim", [text_bytes([195, 169, 97, 195, 169]), text("é")]),
    make_case("trim_nul_input", "trim", [text_bytes([97, 0, 98]), text("a")]),
    make_case("trim_nul_charset", "trim", [text_bytes([97, 0, 98]), text_bytes([0])]),
    make_case("trim_char0", "trim", [text_bytes([0, 32, 0])]),
    make_case("trim_char0_charset", "trim", [text_bytes([0, 97, 0]), text_bytes([0, 32])]),
    make_case("trim_blob", "trim", [blob_bytes([32, 32, 97, 32, 32])]),
    make_case("ltrim_default", "ltrim", [text("  a  ")]),
    make_case("rtrim_default", "rtrim", [text("  a  ")]),
    make_case("ltrim_chars", "ltrim", [text("xyzabc"), text("zyx")]),
    make_case("rtrim_chars", "rtrim", [text("abczz"), text("z")]),
    make_case("ltrim_empty", "ltrim", [text(""), text("x")]),
    make_case("rtrim_empty", "rtrim", [text(""), text("x")]),
    make_case("min_scalar", "min", [value.SqlInt(1), value.SqlInt(2)]),
    make_case("max_scalar", "max", [value.SqlInt(1), value.SqlInt(2)]),
    make_case("min_real_mix", "min", [value.SqlInt(1), value.SqlReal(2.5)]),
    make_case("max_real_mix", "max", [value.SqlInt(1), value.SqlReal(2.5)]),
    make_case("min_int_real", "min", [value.SqlInt(1), value.SqlReal(1.0)]),
    make_case("max_int_real", "max", [value.SqlInt(1), value.SqlReal(1.0)]),
    make_case("min_real_int", "min", [value.SqlReal(1.0), value.SqlInt(1)]),
    make_case("max_real_int", "max", [value.SqlReal(1.0), value.SqlInt(1)]),
    make_case("min_neg", "min", [value.SqlInt(-1), value.SqlInt(-2)]),
    make_case("max_mixed_text", "max", [value.SqlInt(1), text("a")]),
    make_case("min_mixed_text", "min", [value.SqlInt(1), text("a")]),
    make_case("max_with_null", "max", [value.SqlInt(1), value.SqlNull, value.SqlInt(2)]),
    make_case("min_with_null", "min", [value.SqlInt(1), value.SqlNull, value.SqlInt(2)]),
    make_case("max_blobs", "max", [blob_bytes([0]), blob_bytes([1])]),
    make_case("min_blobs", "min", [blob_bytes([0]), blob_bytes([1])]),
    make_case("max_unicode", "max", [text_bytes([195, 168]), text_bytes([195, 169])]),
    make_case("min_unicode", "min", [text_bytes([195, 168]), text_bytes([195, 169])]),
    make_case("max_extremes", "max", [value.SqlInt(9223372036854775807), value.SqlInt(-9223372036854775807 - 1)]),
    make_case("min_extremes", "min", [value.SqlInt(9223372036854775807), value.SqlInt(-9223372036854775807 - 1)]),
    make_case("min_three", "min", [value.SqlInt(3), value.SqlInt(1), value.SqlInt(2)]),
    make_case("max_three", "max", [value.SqlInt(3), value.SqlInt(1), value.SqlInt(2)]),
    make_coll_case("min_nocase_first", "min", [text("a"), text("B")], [2, 0]),
    make_coll_case("max_nocase_first", "max", [text("a"), text("B")], [2, 0]),
    make_coll_case("min_nocase_second", "min", [text("a"), text("B")], [0, 2]),
    make_coll_case("max_nocase_second", "max", [text("a"), text("B")], [0, 2]),
    make_coll_case("min_nocase_ties", "min", [text("a"), text("A")], [2, 0]),
    make_coll_case("max_nocase_ties", "max", [text("a"), text("A")], [2, 0]),
    make_coll_case("min_rtrim_first", "min", [text("a"), text("a  ")], [3, 0]),
    make_coll_case("min_rtrim_second", "min", [text("a  "), text("a")], [0, 3]),
    make_case("typeof_null", "typeof", [value.SqlNull]),
    make_case("typeof_int", "typeof", [value.SqlInt(1)]),
    make_case("typeof_real", "typeof", [value.SqlReal(1.0)]),
    make_case("typeof_text", "typeof", [text("a")]),
    make_case("typeof_blob", "typeof", [blob_bytes([0])]),
    make_case("zeroblob_zero", "zeroblob", [value.SqlInt(0)]),
    make_case("zeroblob_one", "zeroblob", [value.SqlInt(1)]),
    make_case("zeroblob_five", "zeroblob", [value.SqlInt(5)]),
    make_case("zeroblob_neg", "zeroblob", [value.SqlInt(-1)]),
    make_case("zeroblob_min", "zeroblob", [value.SqlInt(-9223372036854775807 - 1)]),
    make_case("zeroblob_text", "zeroblob", [text("3")]),
    make_case("zeroblob_real", "zeroblob", [value.SqlReal(3.9)]),
    make_case("zeroblob_empty_text", "zeroblob", [text("")]),
    make_case("zeroblob_null", "zeroblob", [value.SqlNull]),
    make_case("zeroblob_blob", "zeroblob", [blob_bytes([3])]),
    make_case("like_basic", "like", [text("a%"), text("abc")]),
    make_case("like_middle", "like", [text("%b%"), text("abc")]),
    make_case("like_case", "like", [text("a"), text("A")]),
    make_case("like_case_rev", "like", [text("A"), text("a")]),
    make_case("like_one_empty", "like", [text("_"), text("")]),
    make_case("like_one_char", "like", [text("_"), text("a")]),
    make_case("like_all", "like", [text("%"), text("abc")]),
    make_case("like_all_empty", "like", [text("%"), text("")]),
    make_case("like_empty_empty", "like", [text(""), text("")]),
    make_case("like_empty_text", "like", [text(""), text("a")]),
    make_case("like_escaped", "like", [text("a\\%"), text("a%b"), text("\\")]),
    make_case("like_escaped_extra", "like", [text("a\\%b"), text("a%b"), text("\\")]),
    make_case("like_escape_wildcard", "like", [text("a"), text("a"), text("%")]),
    make_case("like_escape_all", "like", [text("a%"), text("a%b"), text("%")]),
    make_case("like_escape_one", "like", [text("a"), text("a"), text("_")]),
    make_case("like_escape_char_same", "like", [text("a"), text("a"), text("a")]),
    make_case("like_escape_unicode", "like", [text("a%b"), text("aXX%b"), text("é")]),
    make_case("like_unicode_pattern", "like", [text("%é"), text("aéb")]),
    make_case("like_unicode_suffix", "like", [text("a_é"), text("aXé")]),
    make_case("like_unicode_char", "like", [text("_"), text("é")]),
    make_case("like_unicode_same", "like", [text("é"), text("É")]),
    make_case("like_noteq_unicode", "like", [text("é"), text("é")]),
    make_case("like_invalid", "like", [text_bytes([254]), text_bytes([254])]),
    make_case("like_invalid_case", "like", [text_bytes([65]), text_bytes([97])]),
    make_case("like_numbers", "like", [value.SqlInt(1), value.SqlInt(1)]),
    make_case("like_numbers_miss", "like", [value.SqlInt(123), value.SqlInt(2)]),
    make_case("glob_star", "glob", [text("a*"), text("abc")]),
    make_case("glob_case", "glob", [text("A*"), text("abc")]),
    make_case("glob_class", "glob", [text("[a-c]"), text("b")]),
    make_case("glob_neg_class", "glob", [text("[^a]"), text("b")]),
    make_case("glob_one", "glob", [text("?"), text("ab")]),
    make_case("glob_q_empty", "glob", [text("?"), text("")]),
    make_case("glob_star_empty", "glob", [text("*"), text("")]),
    make_case("glob_empty_empty", "glob", [text(""), text("")]),
    make_case("glob_empty_text", "glob", [text(""), text("a")]),
    make_case("glob_emoji", "glob", [text("?"), text("🦀")]),
    make_case("glob_class_range", "glob", [text("a[é-ê]b"), text("aéb")]),
    make_case("glob_class_range2", "glob", [text("a[é-ê]b"), text("aêb")]),
    make_case("glob_class_range_miss", "glob", [text("a[é-ê]b"), text("aëb")]),
    make_case("glob_odd_empty_class", "glob", [text("[]"), text("")]),
    make_case("glob_odd_right", "glob", [text("[]]"), text("]")]),
    make_case("glob_unclosed", "glob", [text("["), text("[")]),
    make_case("glob_unclosed2", "glob", [text("[a"), text("a")]),
    make_case("glob_star_class", "glob", [text("*[ab]"), text("xxa")]),
    make_case("glob_numbers", "glob", [value.SqlInt(123), text("2")]),
  ]
  cases += [
    make_case("like3_escape_null", "like", [text("a"), text("a"), value.SqlNull]),
    make_case("like3_escape_backslash", "like", [text("a\\%"), text("a%b"), text("\\")]),
    make_case("like2_escape_in_pattern", "like", [text("a\\%b"), text("a%b")]),
    make_case("glob_case_upper", "glob", [text("a*"), text("ABC")]),
    make_case("glob_double_star", "glob", [text("a**c"), text("abc")]),
    make_case("glob_qstar", "glob", [text("%?"), text("a")]),
    make_case("trim_multi_chars", "trim", [text("ababxa"), text("ab")]),
    make_case("trim_only_spaces", "trim", [text("     ")]),
    make_case("ltrim_only_spaces", "ltrim", [text("     ")]),
    make_case("rtrim_only_spaces", "rtrim", [text("     ")]),
    make_case("trim_invalid_charset", "trim", [text("abc"), text_bytes([128])]),
    make_case("min_two_types", "min", [text("2"), value.SqlInt(10)]),
    make_case("max_two_types", "max", [text("2"), value.SqlInt(10)]),
    make_case("min_blob_text", "min", [blob_bytes([0]), text("a")]),
    make_case("max_blob_text", "max", [blob_bytes([0]), text("a")]),
    make_case("min_four", "min", [value.SqlInt(9), value.SqlInt(2), value.SqlReal(1.5), value.SqlInt(4)]),
    make_case("max_four", "max", [value.SqlInt(9), value.SqlInt(2), value.SqlReal(1.5), value.SqlInt(4)]),
    make_case("nullif_blob_text", "nullif", [blob_bytes([49]), text("1")]),
    make_case("nullif_text_blob", "nullif", [text("1"), blob_bytes([49])]),
    make_case("nullif_real_text", "nullif", [value.SqlReal(1.0), text("1")]),
    make_case("nullif_negative_zero", "nullif", [value.SqlReal(-0.0), value.SqlReal(0.0)]),
    make_case("round_2p2", "round", [value.SqlReal(2.0), value.SqlInt(2)]),
    make_case("round_neg_2", "round", [value.SqlReal(-2.0)]),
    make_case("round_0", "round", [value.SqlReal(0.0)]),
    make_case("round_0_prec", "round", [value.SqlReal(0.0), value.SqlInt(2)]),
    make_case("round_1e_neg", "round", [value.SqlReal(1.0), value.SqlInt(-3)]),
    make_case("round_int_literal", "round", [value.SqlInt(42)]),
    make_case("round_int_prec", "round", [value.SqlInt(45), value.SqlInt(-1)]),
    make_case("round_705", "round", [value.SqlReal(0.705), value.SqlInt(2)]),
    make_case("round_805", "round", [value.SqlReal(0.805), value.SqlInt(2)]),
    make_case("replace_self", "replace", [text("a"), text("a"), text("a")]),
    make_case("replace_grow", "replace", [text("aaa"), text("a"), text("xy")]),
    make_case("replace_middle", "replace", [text("abab"), text("ab"), text("c")]),
    make_case("replace_longer", "replace", [text("abc"), text("abcd"), text("x")]),
    make_case("instr_long", "instr", [value.SqlInt(12345), value.SqlInt(34)]),
    make_case("instr_real", "instr", [value.SqlReal(1.5), text(".")]),
    make_case("instr_blob_text_empty", "instr", [blob_bytes([97]), text("")]),
    make_case("quote_real_minus", "quote", [value.SqlReal(-1.25)]),
    make_case("quote_real_max", "quote", [value.SqlReal(real_from("1.7976931348623157e308"))]),
    make_case("quote_real_subnormal", "quote", [value.SqlReal(real_from("5e-324"))]),
    make_case("hex_real_subnormal", "hex", [value.SqlReal(real_from("5e-324"))]),
    make_case("hex_real_max", "hex", [value.SqlReal(real_from("1.7976931348623157e308"))]),
    make_case("length_real_max", "length", [value.SqlReal(real_from("1.7976931348623157e308"))]),
    make_case("lower_real_max", "lower", [value.SqlReal(real_from("1.7976931348623157e308"))]),
    make_case("typeof_blob_empty", "typeof", [blob("")]),
    make_case("typeof_text_empty", "typeof", [text("")]),
    make_case("typeof_neg_zero", "typeof", [value.SqlReal(-0.0)]),
    make_case("typeof_inf", "typeof", [value.SqlReal(inf_pos)]),
  ]
  cases
}

pure error_cases(long_pattern: Str) -> List[Case] {
  var cases: List[Case] = []
  let min_int = -9223372036854775807 - 1
  cases += [
    make_case("err_abs0", "abs", []),
    make_case("err_abs2", "abs", [value.SqlInt(1), value.SqlInt(2)]),
    make_case("err_abs_min", "abs", [value.SqlInt(min_int)]),
    make_case("err_coalesce0", "coalesce", []),
    make_case("err_coalesce1", "coalesce", [value.SqlNull]),
    make_case("err_ifnull0", "ifnull", []),
    make_case("err_ifnull1", "ifnull", [value.SqlInt(1)]),
    make_case("err_ifnull3", "ifnull", [value.SqlInt(1), value.SqlInt(2), value.SqlInt(3)]),
    make_case("err_hex0", "hex", []),
    make_case("err_hex2", "hex", [value.SqlInt(1), value.SqlInt(2)]),
    make_case("err_instr0", "instr", []),
    make_case("err_instr1", "instr", [text("a")]),
    make_case("err_instr3", "instr", [text("a"), text("b"), text("c")]),
    make_case("err_changes1", "changes", [value.SqlInt(1)]),
    make_case("err_total_changes1", "total_changes", [text("x")]),
    make_case("err_last_insert_rowid1", "last_insert_rowid", [text("x")]),
    make_case("err_length0", "length", []),
    make_case("err_length2", "length", [text("a"), text("b")]),
    make_case("err_octet_length0", "octet_length", []),
    make_case("err_octet_length2", "octet_length", [text("a"), text("b")]),
    make_case("err_lower0", "lower", []),
    make_case("err_lower2", "lower", [text("A"), text("B")]),
    make_case("err_upper0", "upper", []),
    make_case("err_upper2", "upper", [text("A"), text("B")]),
    make_case("err_min0", "min", []),
    make_case("err_max0", "max", []),
    make_case("err_nullif0", "nullif", []),
    make_case("err_nullif1", "nullif", [text("a")]),
    make_case("err_nullif3", "nullif", [text("a"), text("b"), text("c")]),
    make_case("err_quote0", "quote", []),
    make_case("err_quote2", "quote", [text("a"), text("b")]),
    make_case("err_randomblob0", "randomblob", []),
    make_case("err_randomblob2", "randomblob", [value.SqlInt(1), value.SqlInt(2)]),
    make_case("err_randomblob_big", "randomblob", [value.SqlInt(1000000001)]),
    make_case("err_randomblob_big2", "randomblob", [value.SqlInt(10000000000)]),
    make_case("err_replace0", "replace", []),
    make_case("err_replace1", "replace", [text("a")]),
    make_case("err_replace2", "replace", [text("a"), text("b")]),
    make_case("err_replace4", "replace", [text("a"), text("b"), text("c"), text("d")]),
    make_case("err_round0", "round", []),
    make_case("err_round3", "round", [value.SqlInt(1), value.SqlInt(2), value.SqlInt(3)]),
    make_case("err_substr0", "substr", []),
    make_case("err_substr1", "substr", [text("a")]),
    make_case("err_substr4", "substr", [text("a"), value.SqlInt(1), value.SqlInt(2), value.SqlInt(3)]),
    make_case("err_substring0", "substring", []),
    make_case("err_substring1", "substring", [text("a")]),
    make_case("err_substring4", "substring", [text("a"), value.SqlInt(1), value.SqlInt(2), value.SqlInt(3)]),
    make_case("err_sqlite_version1", "sqlite_version", [text("x")]),
    make_case("err_trim0", "trim", []),
    make_case("err_trim3", "trim", [text("a"), text("b"), text("c")]),
    make_case("err_ltrim0", "ltrim", []),
    make_case("err_ltrim3", "ltrim", [text("a"), text("b"), text("c")]),
    make_case("err_rtrim0", "rtrim", []),
    make_case("err_rtrim3", "rtrim", [text("a"), text("b"), text("c")]),
    make_case("err_typeof0", "typeof", []),
    make_case("err_typeof2", "typeof", [value.SqlInt(1), value.SqlInt(2)]),
    make_case("err_zeroblob0", "zeroblob", []),
    make_case("err_zeroblob2", "zeroblob", [value.SqlInt(1), value.SqlInt(2)]),
    make_case("err_zeroblob_big", "zeroblob", [value.SqlInt(1000000001)]),
    make_case("err_zeroblob_big2", "zeroblob", [value.SqlInt(10000000000)]),
    make_case("err_like0", "like", []),
    make_case("err_like1", "like", [text("a")]),
    make_case("err_like4", "like", [text("a"), text("b"), text("c"), text("d")]),
    make_case("err_like_escape_empty", "like", [text("a"), text("a"), text("")]),
    make_case("err_like_escape_two", "like", [text("a"), text("a"), text("ab")]),
    make_case("err_like_escape_nul", "like", [text("a"), text("a"), text_bytes([0])]),
    make_case("err_like_escape_long", "like", [value.SqlNull, text("a"), text("ab")]),
    make_case("err_glob0", "glob", []),
    make_case("err_glob1", "glob", [text("a")]),
    make_case("err_glob3", "glob", [text("a"), text("b"), text("c")]),
    make_case("err_like_long", "like", [text(long_pattern), text("a")]),
    make_case("err_glob_long", "glob", [text(long_pattern), text("a")]),
  ]
  cases
}

pure state_statements() -> List[Str] {
  var statements: List[Str] = [
    "CREATE TABLE state_t(id INTEGER PRIMARY KEY, v TEXT UNIQUE)",
    "INSERT INTO state_t VALUES (1,'a')",
    "INSERT INTO state_t VALUES (2,'b'),(3,'c')",
    "UPDATE state_t SET v='x' WHERE id=1",
    "UPDATE state_t SET v='y' WHERE id=99",
    "DELETE FROM state_t WHERE id=3",
    "INSERT INTO state_t(id,v) VALUES (100,'z')",
    "INSERT INTO state_t(id,v) VALUES (-5,'n')",
    "INSERT INTO state_t(id,v) VALUES (5,'a')",
    "INSERT OR IGNORE INTO state_t(id,v) VALUES (6,'dup'),(7,'dup2')",
    "INSERT INTO state_t(id,v) VALUES (1,'replace')",
    "DELETE FROM state_t WHERE id=100",
    "DELETE FROM state_t",
    "CREATE TABLE state_u(a INTEGER, b TEXT)",
    "INSERT INTO state_u VALUES (1,'p'),(2,'q'),(3,'r')",
    "UPDATE state_u SET b='s' WHERE a>=2",
    "DELETE FROM state_u WHERE a=1",
    "INSERT INTO state_u DEFAULT VALUES",
    "UPDATE state_u SET a=a+1",
    "DELETE FROM state_u",
  ]
  var step = 0
  while step < 45 {
    statements += [f"INSERT INTO state_u VALUES ({step}, 'k{step}')"]
    if step % 3 == 0 {
      statements += [f"UPDATE state_u SET b='u{step}' WHERE a <= {step}"]
    }
    if step % 5 == 0 {
      statements += [f"DELETE FROM state_u WHERE a = {step}"]
    }
    step += 1
  }
  statements
}

proc run_state_cases(db, report_limit: Int) -> Result[Counts] {
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  for sql in state_statements() {
    match db.execute(sql) {
      Ok(_) => ()
      Err(_) => ()
    }
    let out = db.query("SELECT changes(), total_changes(), last_insert_rowid()", [])?
    if out.rows.len() == 1 {
      let row = out.rows[0]
      let changes_value = cell_int(row[0])
      let total_value = cell_int(row[1])
      let rowid_value = cell_int(row[2])
      let facts = relation.Facts(last_rowid: rowid_value, changes: changes_value, total_changes: total_value, now_ms: BASE_NOW)
      let checks = [
        make_case("state_changes", "changes", []),
        make_case("state_total", "total_changes", []),
        make_case("state_rowid", "last_insert_rowid", []),
      ]
      let expected = [value.SqlInt(changes_value), value.SqlInt(total_value), value.SqlInt(rowid_value)]
      var i = 0
      while i < checks.len() {
        let current = checks[i]
        let native_result = scalar.call(current.name, [], facts)
        comparisons += 1
        match native_result {
          Ok(optional) => match optional {
            null => {
              mismatches += 1
              if reported < report_limit {
                reported += 1
                print f"STATE MISMATCH {current.name}: missing result"
              }
            }
            else => {
              let actual = optional ?? value.SqlNull
              if !same_value(actual, expected[i]) {
                mismatches += 1
                if reported < report_limit {
                  reported += 1
                  print f"STATE MISMATCH {current.name}: native={show_value(actual)} sqlite={show_value(expected[i])}"
                }
              }
            }
          }
          Err(error_value) => {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"STATE MISMATCH {current.name}: error {native_error_message(error_value)}"
            }
          }
        }
        i += 1
      }
    }
  }
  Ok(Counts(name: "state", comparisons: comparisons, mismatches: mismatches))
}

proc run_randomblob_cases(db, cases: List[Case], report_limit: Int) -> Result[Counts] {
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  var start = 0
  let total = cases.len()
  let batch = 100
  while start < total {
    let end = if start + batch < total { start + batch } else { total }
    var rows: List[Str] = []
    var params: List[DbParameter] = []
    var i = start
    while i < end {
      let current = cases[i]
      let built = call_expr(current.name, current.args, current.collations)
      for parameter in built.params { params += [parameter] }
      rows += [f"({i - start}, {built.expr})"]
      i += 1
    }
    let sql = "WITH batch(id, e) AS (VALUES " + rows.join(", ") + ") SELECT id, typeof(e), length(e) FROM batch ORDER BY id"
    let out = db.query(sql, params)?
    var row_index = 0
    while row_index < out.rows.len() {
      let current = cases[start + row_index]
      let kind = cell_string(out.rows[row_index][1])
      let expected_length = cell_int(out.rows[row_index][2])
      comparisons += 1
      match native_value(current) {
        Ok(optional) => match optional {
          null => {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"RANDOMBLOB {current.label}: native missing result"
            }
          }
          else => match optional ?? value.SqlNull {
            value.SqlBlob(data) => {
              if kind != "blob" or data.len() != expected_length {
                mismatches += 1
                if reported < report_limit {
                  reported += 1
                  print f"RANDOMBLOB {current.label}: native length={data.len()} sqlite kind={kind} length={expected_length}"
                }
              }
            }
            other => {
              mismatches += 1
              if reported < report_limit {
                reported += 1
                print f"RANDOMBLOB {current.label}: native type {show_value(other)} sqlite kind={kind}"
              }
            }
          }
        }
        Err(error_value) => {
          mismatches += 1
          if reported < report_limit {
            reported += 1
            print f"RANDOMBLOB {current.label}: native error {native_error_message(error_value)}"
          }
        }
      }
      row_index += 1
    }
    start = end
  }
  Ok(Counts(name: "randomblob", comparisons: comparisons, mismatches: mismatches))
}

proc main() {
  let db = sqlite.memory()?
  let version_rows = db.query("SELECT sqlite_version()", [])?
  var oracle_version = ""
  for row in version_rows.rows {
    oracle_version = cell_string(row[0])
  }
  print f"sqlite_version={oracle_version}"
  if oracle_version != "3.54.1" {
    print "SCALAR REFERENCE FAILED: SQLite 3.54.1 is the oracle"
    exit 1
  }

  let inf_pos = real_from("1e400")
  let inf_neg = real_from("-1e400")
  var all_values = single_case_values(inf_pos, inf_neg)
  var rseed = 20261225
  var ri = 0
  while ri < 30 {
    let drawn = draw_real(rseed, -30, 30)
    rseed = drawn.state
    all_values += [value.SqlReal(drawn.value)]
    ri += 1
  }
  var byte_values: List[value.Value] = []
  var ri_bytes = 0
  while ri_bytes < 20 {
    let length_draw = draw_below(rseed, 24)
    rseed = length_draw.state
    let drawn = draw_ints(rseed, 256, length_draw.value)
    rseed = drawn.state
    let packed = bytes.from_ints(drawn.values) ?? b""
    if ri_bytes % 2 == 0 {
      let item = value.SqlText(packed)
      all_values += [item]
      byte_values += [item]
    } else {
      let item = value.SqlBlob(packed)
      all_values += [item]
      byte_values += [item]
    }
    ri_bytes += 1
  }
  byte_values += [
    text(""), text("a"), text_bytes([97, 0, 98]), text_bytes([0]), text_bytes([195]),
    text_bytes([128]), text_bytes([128, 128]), text_bytes([255]), text_bytes([254, 97]),
    blob(""), blob("a"), blob_bytes([97, 0, 98]), blob_bytes([128, 128]), blob_bytes([255]),
  ]

  var abs_values: List[value.Value] = []
  for item in all_values {
    var skip = false
    match item {
      value.SqlInt(integer) => if integer == -9223372036854775807 - 1 { skip = true }
      else => ()
    }
    if !skip { abs_values += [item] }
  }

  var cases: List[Case] = fixed_cases()
  var seed = 20261225

  let single_names = ["abs", "hex", "length", "lower", "upper", "octet_length", "quote", "typeof"]
  for name in single_names {
    let pool = if name == "abs" { abs_values } else { all_values }
    var index = 0
    for item in pool {
      cases += [make_case(f"{name}_pool_{index}", name, [item])]
      index += 1
    }
  }

  var char_pool = all_values
  var ci = 0
  while ci < 120 {
    let count_draw = draw_below(seed, 6)
    seed = count_draw.state
    let drawn = draw_args(seed, char_pool, count_draw.value)
    seed = drawn.state
    cases += [make_case(f"char_rand_{ci}", "char", drawn.args)]
    ci += 1
  }

  var coalesce_index = 0
  while coalesce_index < 80 {
    let count_draw = draw_below(seed, 3)
    seed = count_draw.state
    let drawn = draw_args(seed, all_values, 2 + count_draw.value)
    seed = drawn.state
    cases += [make_case(f"coalesce_rand_{coalesce_index}", "coalesce", drawn.args)]
    let ifd = draw_args(seed, all_values, 2)
    seed = ifd.state
    cases += [make_case(f"ifnull_rand_{coalesce_index}", "ifnull", ifd.args)]
    coalesce_index += 1
  }

  var instr_index = 0
  while instr_index < 80 {
    let drawn = draw_args(seed, all_values, 2)
    seed = drawn.state
    cases += [make_case(f"instr_rand_{instr_index}", "instr", drawn.args)]
    instr_index += 1
  }

  var replace_index = 0
  while replace_index < 80 {
    let drawn = draw_args(seed, all_values, 3)
    seed = drawn.state
    cases += [make_case(f"replace_rand_{replace_index}", "replace", drawn.args)]
    replace_index += 1
  }

  let precision_pool: List[value.Value] = [
    value.SqlNull, value.SqlInt(-100), value.SqlInt(-5), value.SqlInt(-1), value.SqlInt(0),
    value.SqlInt(1), value.SqlInt(2), value.SqlInt(3), value.SqlInt(4), value.SqlInt(5),
    value.SqlInt(10), value.SqlInt(15), value.SqlInt(16), value.SqlInt(17), value.SqlInt(18),
    value.SqlInt(19), value.SqlInt(20), value.SqlInt(25), value.SqlInt(29), value.SqlInt(30),
    value.SqlInt(31), value.SqlInt(100), value.SqlInt(9223372036854775807),
    value.SqlInt(-9223372036854775807 - 1), text("2"), text("-2"), text("abc"),
    blob_bytes([50]), value.SqlReal(2.9), value.SqlReal(-1.9),
  ]
  var round_index = 0
  while round_index < 120 {
    let reals = draw_args(seed, all_values, 1)
    seed = reals.state
    let precs = draw_args(seed, precision_pool, 1)
    seed = precs.state
    var args: List[value.Value] = [reals.args[0], precs.args[0]]
    if round_index % 5 == 0 { args = [reals.args[0]] }
    cases += [make_case(f"round_rand_{round_index}", "round", args)]
    round_index += 1
  }
  var round_real_index = 0
  while round_real_index < 100 {
    let drawn = draw_real(seed, -20, 20)
    seed = drawn.state
    let precision = draw_below(seed, 32)
    seed = precision.state
    cases += [make_case(f"round_real_{round_real_index}", "round", [value.SqlReal(drawn.value), value.SqlInt(precision.value)])]
    round_real_index += 1
  }
  var round_decimal_index = 0
  while round_decimal_index < 200 {
    let digits_draw = draw_below(seed, 18)
    seed = digits_draw.state
    let drawn = draw_decimal_real(seed, digits_draw.value)
    seed = drawn.state
    let precision = draw_below(seed, 36)
    seed = precision.state
    cases += [make_case(f"round_decimal_{round_decimal_index}", "round", [value.SqlReal(drawn.value), value.SqlInt(precision.value - 2)])]
    round_decimal_index += 1
  }

  let position_pool: List[value.Value> = [
    value.SqlNull, value.SqlInt(-9223372036854775807 - 1), value.SqlInt(-100), value.SqlInt(-10),
    value.SqlInt(-5), value.SqlInt(-3), value.SqlInt(-2), value.SqlInt(-1), value.SqlInt(0),
    value.SqlInt(1), value.SqlInt(2), value.SqlInt(3), value.SqlInt(4), value.SqlInt(5),
    value.SqlInt(10), value.SqlInt(100), value.SqlInt(9223372036854775807),
    value.SqlReal(-1.9), value.SqlReal(0.9), value.SqlReal(1.9), value.SqlReal(2.9),
    text("2"), text("-2"), text("3"), text("abc"), blob_bytes([50]),
  ]
  var substr_index = 0
  while substr_index < 100 {
    let head = draw_args(seed, all_values, 1)
    seed = head.state
    let p1 = draw_args(seed, position_pool, 1)
    seed = p1.state
    let p2 = draw_args(seed, position_pool, 1)
    seed = p2.state
    var args: List[value.Value] = [head.args[0], p1.args[0]]
    if substr_index % 2 == 0 { args = [head.args[0], p1.args[0], p2.args[0]] }
    let name = if substr_index % 2 == 0 { "substr" } else { "substring" }
    cases += [make_case(f"{name}_rand_{substr_index}", name, args)]
    substr_index += 1
  }

  var substr_boundary_index = 0
  while substr_boundary_index < 60 {
    let head = draw_args(seed, all_values, 1)
    seed = head.state
    let a = draw_below(seed, 2147483647)
    let b = draw_below(a.state, 2147483647)
    let sign = draw_below(b.state, 2)
    let raw = a.value.word_shl(33).word_or(b.value.word_shl(2)).word_sar(1)
    let p1_value = if sign.value == 0 { raw } else { 0 - raw }
    seed = sign.state
    let args: List[value.Value] = [head.args[0], value.SqlInt(p1_value)]
    cases += [make_case(f"substr_boundary_{substr_boundary_index}", "substr", args)]
    substr_boundary_index += 1
  }

  let trim_charset_pool: List[value.Value] = [
    value.SqlNull, text(" "), text(""), text("x"), text("xy"), text("ab"), text("é"),
    text(" x"), blob(" "), blob_bytes([0]), blob_bytes([128]), value.SqlInt(32), value.SqlReal(2.5),
  ]
  var trim_index = 0
  while trim_index < 180 {
    let head = draw_args(seed, all_values, 1)
    seed = head.state
    let charset = draw_args(seed, trim_charset_pool, 1)
    seed = charset.state
    var args: List[value.Value] = [head.args[0]]
    if trim_index % 2 == 0 { args += [charset.args[0]] }
    let pick = trim_index % 3
    let name = if pick == 0 { "trim" } else if pick == 1 { "ltrim" } else { "rtrim" }
    cases += [make_case(f"{name}_rand_{trim_index}", name, args)]
    trim_index += 1
  }

  var coll_pool: List[Int] = [0, 0, 0, 0, 1, 2, 3]
  var minmax_index = 0
  while minmax_index < 80 {
    let count_draw = draw_below(seed, 3)
    seed = count_draw.state
    let drawn = draw_args(seed, all_values, 2 + count_draw.value)
    seed = drawn.state
    let codes = draw_ints(seed, coll_pool.len(), drawn.args.len())
    seed = codes.state
    var colls: List[Int] = []
    for code in codes.values { colls += [coll_pool[code]] }
    cases += [make_coll_case(f"min_rand_{minmax_index}", "min", drawn.args, colls)]
    cases += [make_coll_case(f"max_rand_{minmax_index}", "max", drawn.args, colls)]
    minmax_index += 1
  }

  var nullif_index = 0
  while nullif_index < 80 {
    let drawn = draw_args(seed, all_values, 2)
    seed = drawn.state
    let codes = draw_ints(seed, coll_pool.len(), 2)
    seed = codes.state
    let colls: List[Int] = [coll_pool[codes.values[0]], coll_pool[codes.values[1]]]
    cases += [make_coll_case(f"nullif_rand_{nullif_index}", "nullif", drawn.args, colls)]
    nullif_index += 1
  }

  let zeroblob_sizes: List[value.Value] = [
    value.SqlNull, value.SqlInt(-9223372036854775807 - 1), value.SqlInt(-100), value.SqlInt(-5),
    value.SqlInt(-1), value.SqlInt(0), value.SqlInt(1), value.SqlInt(2), value.SqlInt(3),
    value.SqlInt(5), value.SqlInt(16), value.SqlInt(64), value.SqlInt(255), value.SqlInt(256),
    value.SqlInt(1000), value.SqlInt(10000), value.SqlReal(-0.5), value.SqlReal(0.9),
    value.SqlReal(3.9), value.SqlReal(-3.9), text(""), text("0"), text("3"), text("4.9"),
    text("-2"), text("abc"), blob(""), blob_bytes([3]), blob_bytes([0]), text_bytes([51, 48]),
  ]
  var zeroblob_index = 0
  while zeroblob_index < 60 {
    let picked = draw_below(seed, 2000)
    seed = picked.state
    let size_value = picked.value - 100
    cases += [make_case(f"zeroblob_rand_{zeroblob_index}", "zeroblob", [value.SqlInt(size_value)])]
    zeroblob_index += 1
  }
  var zeroblob_fixed = 0
  for item in zeroblob_sizes {
    cases += [make_case(f"zeroblob_fixed_{zeroblob_fixed}", "zeroblob", [item])]
    zeroblob_fixed += 1
  }

  let pattern_tokens: List[Str] = ["a", "b", "A", "c", "%", "_", "[", "]", "^", "-", "*", "?", "é", "🦀", "\\", " "]
  let string_tokens: List[Str] = ["a", "b", "A", "c", "é", "🦀", "%", "_", "*", "?", "[", "]", "-", "^", " ", "\\"]
  let escape_tokens: List[Str] = ["\\", "%", "_", "é", "x", "*", "["]
  var like_index = 0
  while like_index < 120 {
    let pattern_len = draw_below(seed, 9)
    seed = pattern_len.state
    let pattern = draw_text(seed, pattern_tokens, pattern_len.value)
    seed = pattern.state
    let string_len = draw_below(seed, 9)
    seed = string_len.state
    let string_text = draw_text(seed, string_tokens, string_len.value)
    seed = string_text.state
    let args: List[value.Value] = [text(pattern.text), text(string_text.text)]
    cases += [make_case(f"like_rand_{like_index}", "like", args)]
    like_index += 1
  }
  var like3_index = 0
  while like3_index < 80 {
    let pattern_len = draw_below(seed, 8)
    seed = pattern_len.state
    let pattern = draw_text(seed, pattern_tokens, pattern_len.value)
    seed = pattern.state
    let string_len = draw_below(seed, 8)
    seed = string_len.state
    let string_text = draw_text(seed, string_tokens, string_len.value)
    seed = string_text.state
    let esc_pick = draw_below(seed, escape_tokens.len())
    seed = esc_pick.state
    let args: List[value.Value] = [text(pattern.text), text(string_text.text), text(escape_tokens[esc_pick.value])]
    cases += [make_case(f"like3_rand_{like3_index}", "like", args)]
    like3_index += 1
  }
  var like_bytes_index = 0
  while like_bytes_index < 60 {
    let pa = draw_args(seed, byte_values, 1)
    seed = pa.state
    let pb = draw_args(seed, byte_values, 1)
    seed = pb.state
    let args: List[value.Value] = [pa.args[0], pb.args[0]]
    cases += [make_case(f"like_bytes_{like_bytes_index}", "like", args)]
    cases += [make_case(f"glob_bytes_{like_bytes_index}", "glob", args)]
    like_bytes_index += 1
  }
  let escape_byte_values: List[value.Value] = [
    text("\\"), text("%"), text("_"), text("é"), text_bytes([128]), text_bytes([254]), text_bytes([65]),
  ]
  var like3_bytes_index = 0
  while like3_bytes_index < 40 {
    let pa = draw_args(seed, all_values, 1)
    seed = pa.state
    let pb = draw_args(seed, all_values, 1)
    seed = pb.state
    let esc = draw_args(seed, escape_byte_values, 1)
    seed = esc.state
    let args: List[value.Value] = [pa.args[0], pb.args[0], esc.args[0]]
    cases += [make_case(f"like3_bytes_{like3_bytes_index}", "like", args)]
    like3_bytes_index += 1
  }
  var glob_index = 0
  while glob_index < 120 {
    let pattern_len = draw_below(seed, 9)
    seed = pattern_len.state
    let pattern = draw_text(seed, pattern_tokens, pattern_len.value)
    seed = pattern.state
    let string_len = draw_below(seed, 9)
    seed = string_len.state
    let string_text = draw_text(seed, string_tokens, string_len.value)
    seed = string_text.state
    let args: List[value.Value] = [text(pattern.text), text(string_text.text)]
    cases += [make_case(f"glob_rand_{glob_index}", "glob", args)]
    glob_index += 1
  }

  var byte_instr_index = 0
  while byte_instr_index < 100 {
    let drawn = draw_args(seed, byte_values, 2)
    seed = drawn.state
    cases += [make_case(f"instr_bytes_{byte_instr_index}", "instr", drawn.args)]
    byte_instr_index += 1
  }
  var byte_replace_index = 0
  while byte_replace_index < 80 {
    let drawn = draw_args(seed, byte_values, 3)
    seed = drawn.state
    cases += [make_case(f"replace_bytes_{byte_replace_index}", "replace", drawn.args)]
    byte_replace_index += 1
  }
  var byte_trim_index = 0
  while byte_trim_index < 80 {
    let drawn = draw_args(seed, byte_values, 2)
    seed = drawn.state
    let pick = byte_trim_index % 3
    let name = if pick == 0 { "trim" } else if pick == 1 { "ltrim" } else { "rtrim" }
    cases += [make_case(f"{name}_bytes_{byte_trim_index}", name, drawn.args)]
    byte_trim_index += 1
  }
  var byte_substr_index = 0
  while byte_substr_index < 80 {
    let head = draw_args(seed, byte_values, 1)
    seed = head.state
    let p1 = draw_args(seed, position_pool, 1)
    seed = p1.state
    let p2 = draw_args(seed, position_pool, 1)
    seed = p2.state
    var args: List[value.Value] = [head.args[0], p1.args[0]]
    if byte_substr_index % 2 == 0 { args = [head.args[0], p1.args[0], p2.args[0]] }
    cases += [make_case(f"substr_bytes_{byte_substr_index}", "substr", args)]
    byte_substr_index += 1
  }
  var version_index = 0
  while version_index < 50 {
    cases += [make_case(f"version_{version_index}", "sqlite_version", [])]
    version_index += 1
  }
  var char_thousand: List[value.Value] = []
  var char_index = 0
  while char_index < 1000 {
    char_thousand += [value.SqlInt(65)]
    char_index += 1
  }
  cases += [make_case("char_1000_args", "char", char_thousand)]

  var totals = Counts(name: "total", comparisons: 0, mismatches: 0)
  let counts = run_oracle_cases(db, "values", cases, 12)?
  print f"{counts.name}: comparisons={counts.comparisons} mismatches={counts.mismatches}"
  totals.comparisons += counts.comparisons
  totals.mismatches += counts.mismatches

  let long_pattern = "a".repeat(50001) ?? ""
  var err_cases = error_cases(long_pattern)
  var char_over: List[value.Value] = []
  var co_index = 0
  while co_index < 1001 {
    char_over += [value.SqlInt(65)]
    co_index += 1
  }
  err_cases += [make_case("err_char_1001", "char", char_over)]
  var printf_over: List[value.Value] = [text("%d ")]
  var po_index = 0
  while po_index < 1000 {
    printf_over += [value.SqlInt(65)]
    po_index += 1
  }
  err_cases += [make_case("err_printf_1001", "printf", printf_over)]
  var format_over: List[value.Value] = [text("%d ")]
  var fo_index = 0
  while fo_index < 1000 {
    format_over += [value.SqlInt(65)]
    fo_index += 1
  }
  err_cases += [make_case("err_format_1001", "format", format_over)]
  let errs = run_error_cases(db, "errors", err_cases, 12)?
  print f"{errs.name}: comparisons={errs.comparisons} mismatches={errs.mismatches}"
  totals.comparisons += errs.comparisons
  totals.mismatches += errs.mismatches

  let states = run_state_cases(db, 12)?
  print f"{states.name}: comparisons={states.comparisons} mismatches={states.mismatches}"
  totals.comparisons += states.comparisons
  totals.mismatches += states.mismatches

  var randomblob_cases: List[Case] = []
  let randomblob_args: List[value.Value] = [
    value.SqlNull, text(""), text("0"), text("1"), text("4"), text("16"), text("100"),
    blob(""), blob_bytes([4]), value.SqlInt(-9223372036854775807 - 1), value.SqlInt(-5),
    value.SqlInt(-1), value.SqlInt(0), value.SqlInt(1), value.SqlInt(2), value.SqlInt(3),
    value.SqlInt(15), value.SqlInt(16), value.SqlInt(17), value.SqlInt(63), value.SqlInt(64),
    value.SqlInt(100), value.SqlInt(255), value.SqlInt(256), value.SqlInt(1024),
    value.SqlInt(4096), value.SqlInt(100000), value.SqlReal(0.0), value.SqlReal(-0.0),
    value.SqlReal(0.9), value.SqlReal(1.9), value.SqlReal(4.9), value.SqlReal(-0.1),
    value.SqlReal(-3.9), text("abc"),
  ]
  var rb_index = 0
  for item in randomblob_args {
    randomblob_cases += [make_case(f"randomblob_fixed_{rb_index}", "randomblob", [item])]
    rb_index += 1
  }
  var rb_rand = 0
  while rb_rand < 30 {
    let picked = draw_below(seed, 500)
    seed = picked.state
    randomblob_cases += [make_case(f"randomblob_rand_{rb_rand}", "randomblob", [value.SqlInt(picked.value)])]
    rb_rand += 1
  }
  let randomblob_counts = run_randomblob_cases(db, randomblob_cases, 12)?
  print f"{randomblob_counts.name}: comparisons={randomblob_counts.comparisons} mismatches={randomblob_counts.mismatches}"
  totals.comparisons += randomblob_counts.comparisons
  totals.mismatches += randomblob_counts.mismatches

  var per_name: Map[Int] = {}
  for item in cases {
    per_name[item.name] = (per_name.get(item.name) ?? 0) + 1
  }
  let value_functions = [
    "abs", "char", "coalesce", "hex", "ifnull", "instr", "length", "lower", "upper",
    "ltrim", "rtrim", "trim", "max", "min", "nullif", "octet_length", "quote", "replace",
    "round", "substr", "substring", "typeof", "zeroblob", "sqlite_version", "like", "glob",
  ]
  var below_minimum = 0
  for name in value_functions {
    let count = per_name.get(name) ?? 0
    print f"cases {name}={count}"
    if count < 50 { below_minimum += 1 }
  }
  print f"cases randomblob={randomblob_cases.len()} state={states.comparisons / 3}"

  let unknown_facts = base_facts()
  var unknown_ok = false
  match scalar.call("no_such_scalar", [], unknown_facts) {
    Ok(optional) => match optional {
      null => unknown_ok = true
      else => ()
    }
    Err(_) => ()
  }
  var unknown_args_ok = false
  let unknown_operands: List[relation.Operand] = [
    relation.Operand(value: value.SqlInt(1), affinity: value.NoAffinity, collation: null, explicit: false, json: false)
  ]
  match scalar.call("no_such_scalar", unknown_operands, unknown_facts) {
    Ok(optional) => match optional {
      null => unknown_args_ok = true
      else => ()
    }
    Err(_) => ()
  }
  print f"unknown_function: ok={unknown_ok} with_args_ok={unknown_args_ok}"

  var negative_mismatches = 0
  let quote_operands: List[relation.Operand] = [
    relation.Operand(value: value.SqlInt(1), affinity: value.NoAffinity, collation: null, explicit: false, json: false)
  ]
  match scalar.call("quote", quote_operands, unknown_facts) {
    Ok(optional) => match optional {
      null => ()
      else => {
        let actual = optional ?? value.SqlNull
        let deliberately_wrong = text("2")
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

  print f"total: comparisons={totals.comparisons} mismatches={totals.mismatches}"
  db.close()?
  if totals.comparisons == 0 {
    print "SCALAR REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if totals.mismatches > 0 {
    print "SCALAR REFERENCE FAILED"
    exit 1
  }
  if below_minimum > 0 {
    print f"SCALAR REFERENCE FAILED: {below_minimum} functions below 50 cases"
    exit 1
  }
  if states.comparisons < 150 or randomblob_counts.comparisons < 50 {
    print "SCALAR REFERENCE FAILED: state or randomblob coverage too small"
    exit 1
  }
  if !unknown_ok or !unknown_args_ok {
    print "SCALAR REFERENCE FAILED: unknown function did not return null"
    exit 1
  }
  print "SCALAR REFERENCE PASSED"
  exit 0
}
