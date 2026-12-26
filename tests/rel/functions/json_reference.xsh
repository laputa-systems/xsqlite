##! Reference comparison of src/rel/functions/json.xsh against SQLite 3.54.1 over fixed and generated documents, paths, json_each rows, JSONB inputs, subtype calls and refused functions.

use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.functions.json as fn_json
use src.rel.value.number
use sqlite

type SqlCell = Union[Int, Float, Str, Bytes]?
type DbParameter = Union[Int, Float, Str, Bytes, Bool]?
type Case = {label: Str, name: Str, args: List[value.Value]}
type EachCase = {label: Str, input: value.Value, path: value.Value}
type Built = {expr: Str, params: List[DbParameter]}
type Counts = {name: Str, comparisons: Int, mismatches: Int}
type Draw = {value: Int, state: Int}

pure text(s: Str) -> value.Value { value.SqlText(bytes.from_text(s)) }

pure decode_hex(h: Str) -> Bytes {
  var out: List[Int] = []
  var i = 0
  while i + 1 < h.byte_len() {
    let a = hex_value(h.byte_at(i) ?? 0)
    let b = hex_value(h.byte_at(i + 1) ?? 0)
    out += [a * 16 + b]
    i += 2
  }
  bytes.from_ints(out) ?? b""
}

pure text_hex(h: Str) -> value.Value { value.SqlText(decode_hex(h)) }

pure blob_hex(h: Str) -> value.Value { value.SqlBlob(decode_hex(h)) }

pure hex_value(c: Int) -> Int {
  if c >= 48 and c <= 57 { return c - 48 }
  if c >= 97 and c <= 102 { return c - 87 }
  if c >= 65 and c <= 70 { return c - 55 }
  0
}

pure real_expr(r: Float) -> Built {
  let packed = bytes.pack_float(r, "binary64", "big") ?? b""
  var bits = 0
  var i = 0
  while i < 8 {
    bits = bits.word_shl(8).word_or(packed.byte_at(i) ?? 0)
    i += 1
  }
  let exponent_field = bits.word_shr(52).word_and(2047)
  if exponent_field == 2047 {
    if r < 0.0 { return Built(expr: "(-1e400)", params: []) }
    return Built(expr: "(1e400)", params: [])
  }
  Built(expr: "?", params: [r])
}

pure arg_expr(item: value.Value) -> Built {
  match item {
    value.SqlNull => Built(expr: "NULL", params: []),
    value.SqlInt(n) => Built(expr: f"{n}", params: []),
    value.SqlReal(r) => real_expr(r),
    value.SqlText(d) => Built(expr: f"CAST(X'{d.hex()}' AS TEXT)", params: []),
    value.SqlBlob(d) => Built(expr: f"X'{d.hex()}'", params: []),
  }
}

pure call_expr(name: Str, args: List[value.Value]) -> Built {
  var parts: List[Str] = []
  var params: List[DbParameter] = []
  for item in args {
    let built = arg_expr(item)
    parts += [built.expr]
    for p in built.params { params += [p] }
  }
  if name == "->" or name == "->>" {
    Built(expr: "(" + parts[0] + " " + name + " " + parts[1] + ")", params: params)
  } else {
    Built(expr: name + "(" + parts.join(", ") + ")", params: params)
  }
}

pure cell_string(cell: SqlCell) -> Str {
  if cell == null { return "" }
  let d: Any = cell
  if d is Str { return d }
  ""
}

pure cell_int(cell: SqlCell) -> Int {
  if cell == null { return 0 }
  let d: Any = cell
  if d is Int { return d }
  0
}

pure inf_float(negative: Bool) -> Float {
  match bytes.pack_float(0.0, "binary64", "big") {
    Ok(_) => (),
    Err(_) => (),
  }
  if negative { return number.parse_real_text(bytes.from_text("-1e400")).value }
  number.parse_real_text(bytes.from_text("1e400")).value
}

pure decode_cell(row: List[SqlCell], base: Int) -> value.Value {
  let kind = cell_string(row[base])
  if kind == "null" { return value.SqlNull }
  if kind == "integer" {
    let d: Any = row[base + 1]
    if d is Int { return value.SqlInt(d) }
    return value.SqlNull
  }
  if kind == "real" {
    let flag = cell_int(row[base + 3])
    if flag == 1 { return value.SqlReal(inf_float(false)) }
    if flag == -1 { return value.SqlReal(inf_float(true)) }
    let d: Any = row[base + 1]
    if d is Float { return value.SqlReal(d) }
    return value.SqlNull
  }
  let data = decode_hex(cell_string(row[base + 2]))
  if kind == "text" { return value.SqlText(data) }
  if kind == "blob" { return value.SqlBlob(data) }
  value.SqlNull
}

pure decode_oracle(row: List[SqlCell]) -> value.Value {
  decode_cell(row, 0)
}

pure same_value(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right { value.SqlNull => true, else => false },
    value.SqlInt(a) => match right { value.SqlInt(b) => a == b, else => false },
    value.SqlReal(a) => match right {
      value.SqlReal(b) => (bytes.pack_float(a, "binary64", "big") ?? b"") == (bytes.pack_float(b, "binary64", "big") ?? b""),
      else => false,
    },
    value.SqlText(a) => match right { value.SqlText(b) => a == b, else => false },
    value.SqlBlob(a) => match right { value.SqlBlob(b) => a == b, else => false },
  }
}

pure show_value(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL",
    value.SqlInt(n) => f"INT:{n}",
    value.SqlReal(r) => {
      let hex = (bytes.pack_float(r, "binary64", "big") ?? b"").hex()
      f"REAL:{hex}"
    },
    value.SqlText(d) => f"TEXT:{d.hex()}",
    value.SqlBlob(d) => f"BLOB:{d.hex()}",
  }
}

pure show_args(args: List[value.Value]) -> Str {
  var parts: List[Str] = []
  for item in args { parts += [show_value(item)] }
  parts.join(" | ")
}

pure oracle_error_message(raw: Str) -> Str {
  let marker = "SQL logic error: "
  let found = raw.find(marker)
  if found != null {
    let at = (found ?? 0) + marker.byte_len()
    return raw.byte_slice(at, raw.byte_len() - at)
  }
  let other = raw.find(": ")
  if other == null { return raw }
  let at = (other ?? 0) + 2
  raw.byte_slice(at, raw.byte_len() - at)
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

pure native_error_message(error_value: failure.DbError) -> Str {
  match error_value {
    failure.DbError.Sql {message} => message,
    failure.DbError.Unsupported {message, ..} => message,
    failure.DbError.Mismatch {message} => message,
    else => "unclassified",
  }
}

proc native_call(name: Str, args: List[value.Value]) -> Result[value.Value?, failure.DbError] {
  var operands: List[relation.Operand] = []
  for item in args {
    operands += [relation.Operand(value: item, affinity: value.NoAffinity, collation: null, explicit: false, json: false)]
  }
  let facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0)
  fn_json.call(name, operands, facts)
}

pure encode_column_sql(expr: Str) -> Str {
  f"typeof({expr}), CASE typeof({expr}) WHEN 'integer' THEN {expr} WHEN 'real' THEN CASE WHEN {expr} > 1.7976931348623157e308 OR {expr} < -1.7976931348623157e308 THEN NULL ELSE {expr} END ELSE NULL END, CASE typeof({expr}) WHEN 'integer' THEN '' WHEN 'text' THEN lower(hex(CAST({expr} AS BLOB))) WHEN 'blob' THEN lower(hex({expr})) ELSE '' END, CASE WHEN typeof({expr}) = 'real' AND {expr} > 1.7976931348623157e308 THEN 1 WHEN typeof({expr}) = 'real' AND {expr} < -1.7976931348623157e308 THEN -1 ELSE 0 END"
}

proc collect_each(rows: Stream[List[value.Value]]) -> Result[List[List[value.Value]]] {
  var out: List[List[value.Value]] = []
  for row in rows { out += [row] }
  Ok(out)
}

proc run_cases(db, name: Str, cases: List[Case], report_limit: Int) -> Result[Counts] {
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  for current in cases {
    let built = call_expr(current.name, current.args)
    let sql = "SELECT " + encode_column_sql("e") + " FROM (SELECT " + built.expr + " AS e)"
    let oracle = db.query(sql, built.params)
    let native = native_call(current.name, current.args)
    comparisons += 1
    match oracle {
      Ok(out) => match native {
        Ok(optional) => match optional {
          null => {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"MISMATCH {name} {current.label} {current.name} [{show_args(current.args)}]: native missing"
            }
          },
          else => {
            let expected = decode_oracle(out.rows[0])
            let actual = optional ?? value.SqlNull
            if !same_value(actual, expected) {
              mismatches += 1
              if reported < report_limit {
                reported += 1
                print f"MISMATCH {name} {current.label} {current.name} [{show_args(current.args)}]: native={show_value(actual)} sqlite={show_value(expected)}"
              }
            }
          },
        },
        Err(error_value) => {
          mismatches += 1
          if reported < report_limit {
            reported += 1
            print f"MISMATCH {name} {current.label} {current.name}: native error {native_error_message(error_value)}"
          }
        },
      },
      Err(err) => match native {
        Err(error_value) => {
          let native_message = native_error_message(error_value)
          let oracle_message = oracle_error_message(err.message)
          let native_code = failure.result_code(error_value).primary
          let oracle_code = oracle_error_code(err.message)
          if native_message != oracle_message or native_code != oracle_code {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"MISMATCH {name} {current.label} {current.name}: native error '{native_message}' code={native_code} sqlite error '{oracle_message}' code={oracle_code}"
            }
          }
        },
        Ok(_) => {
          mismatches += 1
          if reported < report_limit {
            reported += 1
            print f"MISMATCH {name} {current.label} {current.name}: native succeeded sqlite error '{oracle_error_message(err.message)}'"
          }
        },
      },
    }
  }
  Ok(Counts(name: name, comparisons: comparisons, mismatches: mismatches))
}

proc run_each_cases(db, name: Str, cases: List[EachCase], report_limit: Int) -> Result[Counts] {
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  for current in cases {
    let input_built = arg_expr(current.input)
    let path_built = arg_expr(current.path)
    var params: List[DbParameter] = []
    for p in input_built.params { params += [p] }
    for p in path_built.params { params += [p] }
    var select_parts: List[Str] = []
    for column in ["key", "value", "type", "atom", "id", "parent", "fullkey", "path"] {
      select_parts += [encode_column_sql(column)]
    }
    let sql = "SELECT " + select_parts.join(", ") + " FROM json_each(" + input_built.expr + ", " + path_built.expr + ") ORDER BY rowid"
    let oracle = db.query(sql, params)
    let native = collect_each(fn_json.each(current.input, current.path))
    comparisons += 1
    match oracle {
      Ok(out) => match native {
        Ok(rows) => {
          if out.rows.len() != rows.len() {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"MISMATCH {name} {current.label}: row count native={rows.len()} sqlite={out.rows.len()}"
            }
          } else {
            var row_index = 0
            while row_index < out.rows.len() {
              let row = out.rows[row_index]
              let native_row = rows[row_index]
              var column = 0
              while column < 8 {
                comparisons += 1
                let expected = decode_cell(row, column * 4)
                if !same_value(native_row[column], expected) {
                  mismatches += 1
                  if reported < report_limit {
                    reported += 1
                    print f"MISMATCH {name} {current.label} row {row_index} column {column}: native={show_value(native_row[column])} sqlite={show_value(expected)}"
                  }
                }
                column += 1
              }
              row_index += 1
            }
          }
        },
        Err(failure.DbError.Sql {message}) => {
          mismatches += 1
          if reported < report_limit {
            reported += 1
            print f"MISMATCH {name} {current.label}: native error {message}"
          }
        },
        Err(_) => {
          mismatches += 1
          if reported < report_limit {
            reported += 1
            print f"MISMATCH {name} {current.label}: native unclassified error"
          }
        },
      },
      Err(err) => match native {
        Err(failure.DbError.Sql {message}) => {
          let oracle_message = oracle_error_message(err.message)
          let oracle_code = oracle_error_code(err.message)
          if message != oracle_message or oracle_code != 1 {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"MISMATCH {name} {current.label}: native error '{message}' sqlite error '{oracle_message}' code={oracle_code}"
            }
          }
        },
        Ok(_) => {
          mismatches += 1
          if reported < report_limit {
            reported += 1
            print f"MISMATCH {name} {current.label}: native succeeded sqlite error '{oracle_error_message(err.message)}'"
          }
        },
        Err(_) => {
          mismatches += 1
          if reported < report_limit {
            reported += 1
            print f"MISMATCH {name} {current.label}: native unclassified error"
          }
        },
      },
    }
  }
  Ok(Counts(name: name, comparisons: comparisons, mismatches: mismatches))
}

pure c(label: Str, name: Str, args: List[value.Value]) -> Case { Case(label: label, name: name, args: args) }
pure ec(label: Str, input: value.Value, path: value.Value) -> EachCase { EachCase(label: label, input: input, path: path) }

type GenNode = {body: Bytes, paths: List[Bytes], state: Int}
type GenPath = {path: Bytes, state: Int}
type KeyPool = {canonical: Str, json5: Str, plain: Str, quoted: Str}

pure key_pool() -> List[KeyPool] {
  [
    KeyPool(canonical: "\"a\"", json5: "a", plain: ".a", quoted: ".\"a\""),
    KeyPool(canonical: "\"b\"", json5: "b", plain: ".b", quoted: ".\"b\""),
    KeyPool(canonical: "\"z1\"", json5: "z1", plain: ".z1", quoted: ".\"z1\""),
    KeyPool(canonical: "\"\\u00e9\"", json5: "é", plain: ".é", quoted: ".\"é\""),
    KeyPool(canonical: "\"a b\"", json5: "\"a b\"", plain: ".a b", quoted: ".\"a b\""),
    KeyPool(canonical: "\"a.b\"", json5: "\"a.b\"", plain: "", quoted: ".\"a.b\""),
    KeyPool(canonical: "\"a\"b\"", json5: "\"a\"b\"", plain: "", quoted: ".\"a\"b\""),
    KeyPool(canonical: "\"a\\\\b\"", json5: "\"a\\\\b\"", plain: ".a\\b", quoted: ".\"a\\\\b\""),
    KeyPool(canonical: "\"a\\u0062\"", json5: "\"a\\u0062\"", plain: "", quoted: ".\"a\\u0062\""),
    KeyPool(canonical: "\"1\"", json5: "\"1\"", plain: ".1", quoted: ".\"1\""),
    KeyPool(canonical: "\"\"", json5: "\"\"", plain: "", quoted: ".\"\""),
    KeyPool(canonical: "\"$x\"", json5: "$x", plain: ".$x", quoted: ".\"$x\""),
    KeyPool(canonical: "\"_k\"", json5: "_k", plain: "._k", quoted: ".\"_k\""),
    KeyPool(canonical: "\"a\\/b\"", json5: "\"a/b\"", plain: ".a/b", quoted: ".\"a/b\""),
  ]
}

pure gen_string_literal(state_in: Int, json5: Bool) -> GenNode {
  let draw = draw_below(state_in, 22)
  var state = draw.state
  let pick = draw.value
  let canonical: List[Str] = ["\"\"", "\"a\"", "\"abc\"", "\"é😀\"", "\"a b\"", "\"q\"uote\"", "\"back\\\\slash\"", "\"line\\nbreak\"", "\"tab\\t\"", "\"\\u00e9\"", "\"\\/slash\"", "\"it's\"", "\"null\"", "\"123\"", "\"\\uD83D\\uDE00\"", "\"\\u0000x\""]
  var body = ""
  if pick < canonical.len() {
    body = canonical[pick]
  } else if json5 {
    let extras: List[Str] = ["'single'", "'a\\'b'", "\"\\x41\\x42\"", "\"a\\vb\"", "\"a\\0b\"", "\"a\\\nb\""]
    body = extras[pick % extras.len()]
  } else {
    body = canonical[pick % canonical.len()]
  }
  GenNode(body: bytes.from_text(body), paths: [b"$"], state: state)
}

pure gen_number_literal(state_in: Int, json5: Bool) -> GenNode {
  let draw = draw_below(state_in, 40)
  let state = draw.state
  let pick = draw.value
  let canonical: List[Str] = ["0", "-0", "1", "-1", "42", "-42", "9223372036854775807", "-9223372036854775808", "9223372036854775808", "-9223372036854775809", "1.5", "-0.0", "0.0", "1e3", "1e-3", "1.25e+2", "1e999", "-1e999", "1e-999", "4.9e-324", "123456789012345678901234567890", "0.1", "-2.5"]
  let extras: List[Str] = ["+1", "+0", "0x10", "-0x1f", "0x7fffffffffffffff", "0xffffffffffffffff", "0x11111111111111111", "1.", ".5", "-.5", "1.e2", "Infinity", "-Infinity", "NaN", "QNaN", "+Infinity", "+.5"]
  var body = ""
  if pick < canonical.len() {
    body = canonical[pick]
  } else if json5 {
    body = extras[pick % extras.len()]
  } else {
    body = canonical[pick % canonical.len()]
  }
  GenNode(body: bytes.from_text(body), paths: [b"$"], state: state)
}

pure gen_node(state_in: Int, depth: Int, json5: Bool, path: Bytes) -> GenNode {
  let kind_draw = draw_below(state_in, 100)
  var state = kind_draw.state
  let pick = kind_draw.value
  var paths: List[Bytes] = [path]
  if pick < 12 {
    let leaf = gen_string_literal(state, json5)
    return GenNode(body: leaf.body, paths: paths, state: leaf.state)
  }
  if pick < 30 {
    let leaf = gen_number_literal(state, json5)
    return GenNode(body: leaf.body, paths: paths, state: leaf.state)
  }
  if pick < 36 {
    let words = ["null", "true", "false"]
    let wd = draw_below(state, 3)
    state = wd.state
    return GenNode(body: bytes.from_text(words[wd.value]), paths: paths, state: state)
  }
  if pick < 68 and depth < 4 {
    let count_draw = draw_below(state, 4)
    state = count_draw.state
    let count = count_draw.value
    var parts: List[Str] = ["["]
    var idx = 0
    while idx < count {
      let child_path = match path.utf8() ?? "$" {
        else => bytes.concat([path, b"[", number.integer_text(idx), b"]"]),
      }
      let child = gen_node(state, depth + 1, json5, child_path)
      state = child.state
      if idx > 0 { parts += [","] }
      parts += [bytes_to_str_local(child.body)]
      for p in child.paths { if !paths_has(paths, p) { paths += [p] } }
      idx += 1
    }
    if json5 and count > 0 and (state % 5) == 0 {
      let td = draw_below(state, 2)
      state = td.state
      if td.value == 0 { parts += [", "] } else { parts += [", /*t*/ "] }
    }
    if json5 and (state % 7) == 0 {
      let ws = draw_below(state, 3)
      state = ws.state
      if ws.value == 0 { parts = ["[ "] + parts[1..] }
    }
    parts += ["]"]
    return GenNode(body: bytes.from_text(parts.join("")), paths: paths, state: state)
  }
  if depth < 4 {
    let count_draw = draw_below(state, 4)
    state = count_draw.state
    let count = count_draw.value
    let keys = key_pool()
    var parts: List[Str] = ["{"]
    var idx = 0
    var used_paths: List[Bytes] = []
    while idx < count {
      let kd = draw_below(state, keys.len())
      state = kd.state
      let key = keys[kd.value]
      let body_key = if json5 and (state % 3) == 0 { key.json5 } else { key.canonical }
      let component = if key.plain.byte_len() > 0 and (state % 4) != 0 { key.plain } else { key.quoted }
      let child_path = bytes.concat([path, bytes.from_text(component)])
      let child = gen_node(state, depth + 1, json5, child_path)
      state = child.state
      if idx > 0 { parts += [","] }
      let sep = if json5 and (state % 4) == 0 { " : " } else { ":" }
      parts += [body_key + sep + bytes_to_str_local(child.body)]
      for p in child.paths { if !paths_has(paths, p) { paths += [p] } }
      idx += 1
    }
    if json5 and count > 0 and (state % 6) == 0 {
      let td = draw_below(state, 3)
      state = td.state
      if td.value == 0 { parts += [",\n"] } else if td.value == 1 { parts += ["/*end*/, "] } else { parts += [","] }
    }
    if json5 and (state % 9) == 0 { parts = ["{\n"] + parts[1..] }
    parts += ["}"]
    return GenNode(body: bytes.from_text(parts.join("")), paths: paths, state: state)
  }
  let fallback = gen_string_literal(state, json5)
  GenNode(body: fallback.body, paths: paths, state: fallback.state)
}

pure paths_has(paths: List[Bytes], item: Bytes) -> Bool {
  for p in paths { if p == item { return true } }
  false
}

pure bytes_to_str_local(data: Bytes) -> Str { data.utf8() ?? "" }

pure gen_path(state_in: Int) -> GenPath {
  var state = state_in
  var path = "$"
  let steps_draw = draw_below(state, 4)
  state = steps_draw.state
  var steps = steps_draw.value
  let keys = key_pool()
  while steps > 0 {
    let choice = draw_below(state, 10)
    state = choice.state
    if choice.value < 4 {
      let kd = draw_below(state, keys.len())
      state = kd.state
      let pair = keys[kd.value]
      let token = if pair.plain.byte_len() > 0 and (state % 2) == 0 { pair.plain } else { pair.quoted }
      path += token
    } else if choice.value < 7 {
      let idx_draw = draw_below(state, 4)
      state = idx_draw.state
      path += f"[{idx_draw.value}]"
    } else if choice.value == 7 {
      path += "[#]"
    } else if choice.value == 8 {
      let n_draw = draw_below(state, 3)
      state = n_draw.state
      path += f"[#{0 - n_draw.value}]"
    } else {
      let bad = [".", "[", "[x]", "[]", "[#-]", "..", ".a.", "[0]x", "$x"]
      let bd = draw_below(state, bad.len())
      state = bd.state
      path += bad[bd.value]
    }
    steps -= 1
  }
  GenPath(path: bytes.from_text(path), state: state)
}

pure draw_below(state_in: Int, bound: Int) -> Draw {
  let state = (state_in * 1103515245 + 12345).word_and(2147483647)
  Draw(value: state % bound, state: state)
}

type GenValue = {v: value.Value, state: Int}

pure gen_value(state_in: Int) -> GenValue {
  let d = draw_below(state_in, 10)
  let state = d.state
  let pick = d.value
  if pick == 0 { return {v: value.SqlNull, state: state} }
  if pick == 1 { return {v: value.SqlInt(0), state: state} }
  if pick == 2 { return {v: value.SqlInt(42), state: state} }
  if pick == 3 { return {v: value.SqlInt(-7), state: state} }
  if pick == 4 { return {v: value.SqlReal(1.5), state: state} }
  if pick == 5 { return {v: value.SqlReal(-0.0), state: state} }
  if pick == 6 { return {v: text("hello"), state: state} }
  if pick == 7 { return {v: text_hex("61c3a9"), state: state} }
  if pick == 8 { return {v: text(""), state: state} }
  {v: blob_hex("41"), state: state}
}


pure fixed_cases() -> List[Case] {
  [
    c("json1", "json", [text("{\"b\": 2, \"a\": [1, 2]}")]),
    c("json2", "json", [text("  [1, true, null, \"x\"]  ")]),
    c("json3", "json", [text("1e3")]),
    c("json4", "json", [text("-0.0")]),
    c("json5", "json", [text("0x10")]),
    c("json6", "json", [text("1.")]),
    c("json7", "json", [text(".5")]),
    c("json8", "json", [text("+1")]),
    c("json9", "json", [text("Infinity")]),
    c("json10", "json", [text("NaN")]),
    c("json11", "json", [text("{\"a\":1,}")]),
    c("json12", "json", [text("{a:1, b:2}")]),
    c("json13", "json", [text("\"a\\nb\"")]),
    c("json14", "json", [text("\"a\\\\u00e9\"")]),
    c("json15", "json", [text("")]),
    c("json16", "json", [text("{bad}")]),
    c("json17", "json", [value.SqlNull]),
    c("json18", "json", [value.SqlInt(0)]),
    c("json19", "json", [value.SqlReal(1.5)]),
    c("json20", "json", [blob_hex("00")]),
    c("json21", "json", [blob_hex("7b7d")]),
    c("json22", "json", [blob_hex("41")]),
    c("json23", "json", [text("{\"a\\u0062\":1}")]),
    c("json24", "json", [text("'single'")]),
    c("json25", "json", [text("/* c */ [1]")]),
    c("json26", "json", [text("// c\n[1]")]),
    c("json27", "json", [text("[1,]")]),
    c("json28", "json", [text("[01]")]),
    c("json29", "json", [text("1e")]),
    c("json30", "json", [text("0xffffffffffffffff")]),
    c("json31", "json", [text("0x11111111111111111")]),
    c("json32", "json", [text("\"\\u00e9\\uD83D\\uDE00\"")]),
    c("json33", "json", [text("\"a\\vb\"")]),
    c("json34", "json", [text("\"a\\x41b\"")]),
    c("json35", "json", [text("\"a\\0b\"")]),
    c("json36", "json", [text("{\\u0061:1}")]),
    c("json37", "json", [text("{$a:1}")]),
    c("json38", "json", [text("{1a:1}")]),
    c("json39", "json", [text("\"a\nb\"")]),
    c("json40", "json", [text("\"a\\\nb\"")]),
    c("json41", "json", [text("[1]")]),
    c("json42", "json", [text("{}")]),
    c("json43", "json", []),
    c("array1", "json_array", []),
    c("array2", "json_array", [value.SqlInt(1), text("a"), value.SqlNull, value.SqlReal(1.5), text("[1,2]")]),
    c("array3", "json_array", [blob_hex("00"), value.SqlInt(2)]),
    c("array4", "json_array", [blob_hex("41")]),
    c("array5", "json_array", [value.SqlReal(1e308)]),
    c("array6", "json_array", [text_hex("61c3a9f09f9880")]),
    c("len1", "json_array_length", [text("[]")]),
    c("len2", "json_array_length", [text("[1,2,3]")]),
    c("len3", "json_array_length", [text("{\"a\":[1,2]}"), text("$.a")]),
    c("len4", "json_array_length", [text("[1,2]"), text("$.x")]),
    c("len5", "json_array_length", [text("[1,2]"), text("$[#-1]")]),
    c("len6", "json_array_length", [text("[1,2]"), text("x")]),
    c("len7", "json_array_length", [text("[1,2]"), value.SqlNull]),
    c("len8", "json_array_length", [value.SqlNull]),
    c("type1", "json_type", [text("{\"a\":1}")]),
    c("type2", "json_type", [text("{\"a\":1}"), text("$.a")]),
    c("type3", "json_type", [text("{\"a\":1}"), text("$.b")]),
    c("type4", "json_type", [text("notjson")]),
    c("type5", "json_type", [text("123")]),
    c("type6", "json_type", [text("1.5")]),
    c("type7", "json_type", [text("[true,false,null]")]),
    c("valid1", "json_valid", [text("{}")]),
    c("valid2", "json_valid", [text("{a:1}")]),
    c("valid3", "json_valid", [text("{a:1}"), value.SqlInt(2)]),
    c("valid4", "json_valid", [text("[1,]"), value.SqlInt(1)]),
    c("valid5", "json_valid", [text("[1,]"), value.SqlInt(2)]),
    c("valid6", "json_valid", [value.SqlNull]),
    c("valid7", "json_valid", [text("{}"), value.SqlInt(0)]),
    c("valid8", "json_valid", [text("{}"), text("x")]),
    c("valid9", "json_valid", [text("{\"a\":1}"), value.SqlInt(8)]),
    c("valid10", "json_valid", [text("{\"a\":1}"), value.SqlInt(7)]),
    c("valid11", "json_valid", [blob_hex("00")]),
    c("valid12", "json_valid", [blob_hex("00"), value.SqlInt(4)]),
    c("valid13", "json_valid", [blob_hex("00"), value.SqlInt(8)]),
    c("valid14", "json_valid", [blob_hex("7b7d"), value.SqlInt(1)]),
    c("valid15", "json_valid", [value.SqlInt(123)]),
    c("object1", "json_object", []),
    c("object2", "json_object", [text("a"), value.SqlInt(1), text("b"), text("x")]),
    c("object3", "json_object", [text("a")]),
    c("object4", "json_object", [value.SqlNull, value.SqlInt(1)]),
    c("object5", "json_object", [value.SqlInt(1), text("x")]),
    c("object6", "json_object", [blob_hex("61"), value.SqlInt(1)]),
    c("object7", "json_object", [text("a"), blob_hex("41")]),
    c("extract1", "json_extract", [text("{\"a\":1}"), text("$.a")]),
    c("extract2", "json_extract", [text("{\"a\":\"x\"}"), text("$.a")]),
    c("extract3", "json_extract", [text("{\"a\":null}"), text("$.a")]),
    c("extract4", "json_extract", [text("{\"a\":1.5}"), text("$.a")]),
    c("extract5", "json_extract", [text("{\"a\":[1,2]}"), text("$.a")]),
    c("extract6", "json_extract", [text("{\"a\":1}"), text("$.b")]),
    c("extract7", "json_extract", [text("{\"a\":1}")]),
    c("extract8", "json_extract", []),
    c("extract9", "json_extract", [text("{\"a\":1}"), text("$.a"), text("$.b")]),
    c("extract10", "json_extract", [text("[1,2,3]"), text("$[0]"), text("$[2]")]),
    c("extract11", "json_extract", [text("{\"a\":1}"), text("$.a"), value.SqlNull]),
    c("extract12", "json_extract", [text("{\"a\":1}"), text("bad")]),
    c("extract13", "json_extract", [value.SqlNull, text("$")]),
    c("extract14", "json_extract", [text("{\"a\":9223372036854775808}"), text("$.a")]),
    c("extract15", "json_extract", [text("{\"a\":0x10}"), text("$.a")]),
    c("extract16", "json_extract", [text("{\"a\":0x8000000000000000}"), text("$.a")]),
    c("extract17", "json_extract", [text("{\"a\":0xffffffffffffffff}"), text("$.a")]),
    c("extract18", "json_extract", [text("{\"a\":1e999}"), text("$.a")]),
    c("extract19", "json_extract", [text("{\"a\":1.}"), text("$.a")]),
    c("extract20", "json_extract", [text("{\"a\":1,\"a\":2}"), text("$.a")]),
    c("extract21", "json_extract", [text("{\"a\":1}"), text("$.\"a\"")]),
    c("extract22", "json_extract", [text("{\"a\\u0062\":1}"), text("$.\"a\\u0062\"")]),
    c("extract23", "json_extract", [text("{\"ab\":1}"), text("$.a\\u0062")]),
    c("extract24", "json_extract", [text("[1,2]"), text("$[#-1]")]),
    c("extract25", "json_extract", [text("[1,2]"), text("$[#-3]")]),
    c("extract26", "json_extract", [text("[1]"), text("$[0")]),
    c("extract27", "json_extract", [text("[1]"), text("$[0]x")]),
    c("extract28", "json_extract", [text("[1]"), text("$[#-]")]),
    c("extract29", "json_extract", [text("[1]"), text("$.a")]),
    c("extract30", "json_extract", [text("[1]"), text("$[0]")]),
    c("arrow1", "->", [text("{\"a\":1}"), text("$.a")]),
    c("arrow2", "->", [text("{\"a\":\"x\"}"), text("$.a")]),
    c("arrow3", "->", [text("{\"a\":[1,2]}"), text("$.a")]),
    c("arrow4", "->", [text("{\"a\":1}"), text("a")]),
    c("arrow5", "->>", [text("{\"a\":\"x\"}"), text("$.a")]),
    c("arrow6", "->>", [text("{\"a\":[1,2]}"), text("$.a")]),
    c("arrow7", "->>", [text("[1,2]"), value.SqlInt(1)]),
    c("arrow8", "->>", [text("[1,2]"), value.SqlInt(-1)]),
    c("arrow9", "->>", [text("{\"a\":1}"), text("")]),
    c("arrow10", "->>", [value.SqlNull, text("$.a")]),
    c("arrow11", "->>", [text("{\"a\":1}"), value.SqlNull]),
    c("set1", "json_set", [text("{\"a\":1}"), text("$.a"), value.SqlInt(2)]),
    c("set2", "json_set", [text("{}"), text("$.b"), value.SqlInt(3)]),
    c("set3", "json_set", [text("{\"a\":1}"), text("$.a.b"), value.SqlInt(3)]),
    c("set4", "json_set", [text("[1,2]"), text("$[#]"), value.SqlInt(3)]),
    c("set5", "json_set", [text("[1,2]"), text("$[#-1]"), value.SqlInt(9)]),
    c("set6", "json_set", [text("{}"), text("$.a.b"), value.SqlInt(1)]),
    c("set7", "json_set", [text("{}"), text("$.a[0]"), value.SqlInt(2)]),
    c("set8", "json_set", [text("{}"), text("$.a[2]"), value.SqlInt(1)]),
    c("set9", "json_set", [text("{\"a\":1}"), value.SqlNull, value.SqlInt(1)]),
    c("set10", "json_set", [text("{\"a\":1}"), text("$"), value.SqlInt(1)]),
    c("set11", "json_set", [text("{\"a\":1}"), text("$."), value.SqlInt(1)]),
    c("set12", "json_set", [text("{\"a\":1}"), text("bad"), value.SqlInt(1)]),
    c("set13", "json_set", [text("{\"a\":1}"), text("$.a"), blob_hex("41")]),
    c("set14", "json_set", [value.SqlNull, text("$.a"), value.SqlInt(1)]),
    c("set15", "json_set", []),
    c("set16", "json_set", [text("{}")]),
    c("set17", "json_set", [text("{}"), text("$")]),
    c("set18", "json_set", [text("{\"a\":1,\"a\":2}"), text("$.a"), value.SqlInt(9)]),
    c("set19", "json_set", [text("{}"), text("$.\"a\\u0062\""), value.SqlInt(2)]),
    c("set20", "json_set", [text("{\"a\":1}"), text("$.b"), value.SqlReal(1.0)]),
    c("remove1", "json_remove", [text("{\"a\":1,\"b\":2}"), text("$.a")]),
    c("remove2", "json_remove", [text("{\"a\":1}")]),
    c("remove3", "json_remove", [text("{\"a\":1}"), text("$")]),
    c("remove4", "json_remove", [text("[1,2,3]"), text("$[1]"), text("$[0]")]),
    c("remove5", "json_remove", [text("{\"a\":1,\"a\":2}"), text("$.a")]),
    c("remove6", "json_remove", []),
    c("remove7", "json_remove", [value.SqlNull, text("$.a")]),
    c("remove8", "json_remove", [text("{\"a\":1}"), value.SqlNull]),
    c("remove9", "json_remove", [text("[1,2]"), text("$[#]")]),
    c("patch1", "json_patch", [text("{\"a\":1,\"b\":2}"), text("{\"b\":3,\"c\":4}")]),
    c("patch2", "json_patch", [text("{\"a\":{\"b\":1,\"c\":2}}"), text("{\"a\":{\"b\":null,\"d\":3}}")]),
    c("patch3", "json_patch", [text("{\"a\":1}"), text("{\"a\":null}")]),
    c("patch4", "json_patch", [text("{\"a\":1}"), text("[1,2]")]),
    c("patch5", "json_patch", [text("{\"a\":1}"), text("{\"a\":3}")]),
    c("patch6", "json_patch", [text("{\"a\":1}"), text("{\"a\":{\"b\":2}}")]),
    c("patch7", "json_patch", [value.SqlNull, text("{}")]),
    c("patch8", "json_patch", [text("{}")]),
    c("patch9", "json_patch", [text("notjson"), text("{}")]),
    c("patch10", "json_patch", [text("{\"a\":1}"), text("{\"a\":null,\"b\":null}")]),
    c("ws_nbsp", "json", [text_hex("c2a05b315d")]),
    c("ws_ogham", "json", [text_hex("e19a805b315d")]),
    c("ws_u2028", "json", [text_hex("e280a85b315d")]),
    c("ws_u3000", "json", [text_hex("e380805b315d")]),
    c("ws_bom", "json", [text_hex("efbbbf5b315d")]),
    c("ws_vtab", "json", [text_hex("0b5b315d")]),
    c("ws_ff", "json", [text_hex("0c5b315d")]),
    c("ws_comment1", "json", [text("/*x*/ [1 /*y*/ , /*z*/ 2] // end\n")]),
    c("ws_comment2", "json", [text("// line\r\n[1]")]),
    c("ws_comment_unclosed", "json", [text("[1] /*x")]),
    c("ws_comment_unclosed2", "json", [text("/*x [1]")]),
    c("ws_valid_bom", "json_valid", [text_hex("efbbbf5b315d")]),
    c("ws_valid_bom2", "json_valid", [text_hex("efbbbf5b315d"), value.SqlInt(2)]),
    c("ws_comment_valid", "json_valid", [text("/*x*/[1]")]),
    c("ws_comment_valid2", "json_valid", [text("/*x*/[1]"), value.SqlInt(2)]),
    c("ws_line_eof", "json", [text("[1]//end")]),
    c("id_unicode5", "json", [text_hex("7be9ad81efbc9a317d")]),
    c("nul_text", "json", [text_hex("310067")]),
    c("nul_text2", "json", [text_hex("5b31005d")]),
    c("nul_valid", "json_valid", [text_hex("310067")]),
    c("nul_path", "json_extract", [text("{\"a\":1}"), text_hex("242e610078")]),
    c("nul_path2", "json_extract", [text("{\"a\":1}"), text_hex("00247d")]),
    c("nul_set", "json_set", [text("{}"), text_hex("242e610078"), value.SqlInt(1)]),
    c("nul_array_val", "json_array", [text_hex("610062")]),
    c("nul_object_key", "json_object", [text_hex("610062"), value.SqlInt(1)]),
    c("nul_json_string", "json", [text_hex("7b2261223a22310078227d")]),
    c("nul_json_escape", "json", [text_hex("7b2261223a225c753030303078227d")]),
    c("quote_label_control", "json_object", [text_hex("610a62"), value.SqlInt(1)]),
    c("text_control", "json_array", [text_hex("610a6209")]),
    c("single_quote_plain", "json", [text("'abc'")]),
    c("single_quote_dq", "json", [text("'a\"b'")]),
    c("single_quote_escape", "json", [text_hex("27615c276227")]),
    c("json5_v_escape", "json", [text_hex("22615c766222")]),
    c("json5_x_escape", "json", [text_hex("22615c7834316222")]),
    c("json5_x_high", "json", [text_hex("22615c7866666222")]),
    c("json5_zero", "json", [text_hex("22615c306222")]),
    c("json5_zero_digit", "json", [text_hex("22615c30316222")]),
    c("json5_esc_nl", "json", [text_hex("22615c0a6222")]),
    c("json5_esc_crlf", "json", [text_hex("22615c0d0a6222")]),
    c("json5_esc_u2028", "json", [text_hex("22615ce280a86222")]),
    c("json5_raw_control", "json", [text_hex("22610a6222")]),
    c("json5_surrogate", "json", [text("{\"a\":\"\\uD83D\\uDE00\"}")]),
    c("json5_lone_surrogate", "json", [text("\"\\uD800\"")]),
    c("extract_lone_surrogate", "json_extract", [text("\"\\uD800\""), text("$")]),
    c("num_plus_float", "json", [text("+1.5")]),
    c("num_plus_zero", "json", [text("+0")]),
    c("num_hex_upper", "json", [text("0XAb")]),
    c("num_neg_hex_zero", "json", [text("-0x0")]),
    c("num_leading_dot_e", "json", [text(".5e2")]),
    c("num_bad_dot_e", "json", [text(".e2")]),
    c("num_bad_exp", "json", [text("1e+")]),
    c("num_bad_hex", "json", [text("0x")]),
    c("num_neg_inf_lower", "json", [text("-inf")]),
    c("num_neg_infinity_upper", "json", [text("-INFINITY")]),
    c("num_plus_infinity", "json", [text("+INFINITY")]),
    c("num_inf_upper", "json", [text("INF")]),
    c("num_nan_upper", "json", [text("NAN")]),
    c("num_snan", "json", [text("SNaN")]),
    c("num_qnan", "json", [text("QNaN")]),
    c("num_nan_neg", "json", [text("-NaN")]),
    c("num_inf_junk", "json", [text("Infinityx")]),
    c("num_1_0", "json", [text("1.0")]),
    c("extract_neg_zero_float", "json_extract", [text("{\"a\":-0.0}"), text("$.a")]),
    c("extract_neg_zero_int", "json_extract", [text("{\"a\":-0}"), text("$.a")]),
    c("extract_big_int", "json_extract", [text("{\"a\":9223372036854775808}"), text("$.a")]),
    c("extract_huge_int", "json_extract", [text("{\"a\":1234567890123456789012345}"), text("$.a")]),
    c("extract_min_int", "json_extract", [text("{\"a\":-9223372036854775808}"), text("$.a")]),
    c("extract_below_min", "json_extract", [text("{\"a\":-9223372036854775809}"), text("$.a")]),
    c("extract_hex_17", "json_extract", [text("{\"a\":0x11111111111111111}"), text("$.a")]),
    c("extract_hex_leading", "json_extract", [text("{\"a\":0x000000000000000001}"), text("$.a")]),
    c("valid_hex17", "json_valid", [text("0x11111111111111111")]),
    c("valid_hex17_2", "json_valid", [text("0x11111111111111111"), value.SqlInt(2)]),
    c("valid_plus_1", "json_valid", [text("+1"), value.SqlInt(1)]),
    c("valid_plus_2", "json_valid", [text("+1"), value.SqlInt(2)]),
    c("valid_raw_nl", "json_valid", [text_hex("22610a6222"), value.SqlInt(1)]),
    c("valid_raw_nl2", "json_valid", [text_hex("22610a6222"), value.SqlInt(2)]),
    c("valid_trails", "json_valid", [text("{} "), value.SqlInt(1)]),
    c("valid_trails2", "json_valid", [text("{} /*x*/"), value.SqlInt(1)]),
    c("valid_trails3", "json_valid", [text("{} /*x*/"), value.SqlInt(2)]),
    c("valid_empty", "json_valid", [text("")]),
    c("valid_blob_text_nul", "json_valid", [blob_hex("310067")]),
    c("valid_blob_nul2", "json_valid", [blob_hex("310067"), value.SqlInt(2)]),
    c("valid_flags_float", "json_valid", [text("{}"), value.SqlReal(1.9)]),
    c("valid_flags_neg", "json_valid", [text("{}"), value.SqlReal(-1.0)]),
    c("valid_flags_text_num", "json_valid", [text("{}"), text(" 3xyz")]),
    c("valid_flags_blob", "json_valid", [text("{}"), blob_hex("32")]),
    c("valid_all15", "json_valid", [text("{a:1}"), value.SqlInt(15)]),
    c("valid_blob_4_8", "json_valid", [blob_hex("00"), value.SqlInt(12)]),
    c("valid_blob_5", "json_valid", [blob_hex("7b7d"), value.SqlInt(5)]),
    c("valid_blob_9", "json_valid", [blob_hex("7b7d"), value.SqlInt(9)]),
    c("valid_blob_6", "json_valid", [blob_hex("7b7d"), value.SqlInt(6)]),
    c("valid_blob_10", "json_valid", [blob_hex("7b7d"), value.SqlInt(10)]),
    c("array_file_key", "json_array", [text_hex("610062"), value.SqlInt(1)]),
    c("object_key_quote", "json_object", [text("a\"b"), value.SqlInt(1)]),
    c("object_key_back", "json_object", [text("a\\b"), value.SqlInt(1)]),
    c("object_key_ctrl", "json_object", [text_hex("610962"), value.SqlInt(1)]),
    c("object_key_nul", "json_object", [text_hex("610062"), value.SqlInt(1)]),
    c("array_real_negzero", "json_array", [value.SqlReal(-0.0)]),
    c("array_real_1e308", "json_array", [value.SqlReal(1e308)]),
    c("array_real_sub", "json_array", [value.SqlReal(number.parse_real_text(bytes.from_text("5e-324")).value)]),
    c("set_real_inf", "json_set", [text("{}"), text("$.a"), value.SqlReal(number.parse_real_text(bytes.from_text("1e400")).value)]),
    c("set_real_neginf", "json_set", [text("{}"), text("$.a"), value.SqlReal(number.parse_real_text(bytes.from_text("-1e400")).value)]),
    c("set_real_negzero", "json_set", [text("{}"), text("$.a"), value.SqlReal(-0.0)]),
    c("set_real_1", "json_set", [text("{}"), text("$.a"), value.SqlReal(1.0)]),
    c("json_real_inf", "json", [value.SqlReal(number.parse_real_text(bytes.from_text("1e400")).value)]),
    c("json_real_neginf", "json", [value.SqlReal(number.parse_real_text(bytes.from_text("-1e400")).value)]),
    c("extract_1_5_real", "json_extract", [text("{\"a\":1.5}"), text("$.a")]),
    c("extract_1e308_real", "json_extract", [text("{\"a\":1e308}"), text("$.a")]),
    c("extract_1e-999_real", "json_extract", [text("{\"a\":1e-999}"), text("$.a")]),
    c("extract_subnormal", "json_extract", [text("{\"a\":4.9e-324}"), text("$.a")]),
    c("arrow_int_idx", "->>", [text("[10,20]"), value.SqlInt(1)]),
    c("arrow_int_neg_idx", "->>", [text("[10,20]"), value.SqlInt(-1)]),
    c("arrow_int_missing", "->>", [text("[10,20]"), value.SqlInt(5)]),
    c("arrow_text_bracket", "->>", [text("[10,20]"), text("[1]")]),
    c("arrow_text_label_num", "->>", [text("{\"1\":5}"), text("1")]),
    c("arrow_text_bad_bracket", "->>", [text("[10]"), text("[]")]),
    c("arrow_text_space", "->>", [text("{\"a b\":1}"), text("a b")]),
    c("arrow_real_path", "->>", [text("{\"1.5\":9}"), value.SqlReal(1.5)]),
    c("patch_dup_key", "json_patch", [text("{\"a\":1,\"a\":2}"), text("{\"a\":3}")]),
    c("patch_label_keep", "json_patch", [text("{\"a\\u0062\":1}"), text("{\"ab\":2}")]),
    c("patch_new_label", "json_patch", [text("{\"a\":1}"), text("{\"a\\u0062\":2}")]),
    c("patch_nested_new", "json_patch", [text("{\"a\":{\"x\":1}}"), text("{\"a\":{\"y\":2}}")]),
    c("patch_target_notobj", "json_patch", [text("{\"a\":1}"), text("{\"b\":{\"c\":null}}")]),
    c("patch_null_target", "json_patch", [text("null"), text("{\"a\":1}")]),
    c("patch_scalar_patch", "json_patch", [text("[1]"), text("3")]),
    c("patch_array_target_obj_patch", "json_patch", [text("[1,2]"), text("{\"a\":1}")]),
    c("set_path_null_skip", "json_set", [text("{\"a\":1}"), value.SqlNull, blob_hex("41")]),
    c("set_badpath_before_val", "json_set", [text("{}"), text("bad"), blob_hex("41")]),
    c("set_quoted_empty", "json_set", [text("{\"\":1}"), text("$.\"\""), value.SqlInt(2)]),
    c("set_quoted_dot", "json_set", [text("{\"a.b\":1}"), text("$.\"a.b\""), value.SqlInt(2)]),
    c("remove_quoted", "json_remove", [text("{\"a.b\":1}"), text("$.\"a.b\"")]),
    c("extract_quoted_escape", "json_extract", [text("{\"a\"b\":1}"), text("$.\"a\"b\"")]),
    c("extract_quoted_backslash", "json_extract", [text("{\"a\\\\b\":1}"), text("$.\"a\\\\b\"")]),
  ]
}

pure fixed_each_cases() -> List[EachCase] {
  [
    ec("each1", text("{\"a\":1,\"b\":[2,3],\"c\":{\"d\":\"x\"}}"), text("$")),
    ec("each2", text("[10,null,\"x\",true,{\"k\":1}]"), text("$")),
    ec("each3", text("{\"a\":[7,8]}"), text("$.a")),
    ec("each4", text("{\"a\":1}"), text("$.a")),
    ec("each5", text("123"), text("$")),
    ec("each6", text("{\"a\\u0062\":1}"), text("$")),
    ec("each7", text("{\"a\"b\":1}"), text("$")),
    ec("each8", text_hex("7b22c3a9223a317d"), text("$")),
    ec("each9", text("{\"a\":1,\"a\":2}"), text("$")),
    ec("each10", text("{\"a\":{\"b\":[1,2]}}"), text("$.a.b")),
    ec("each11", text("[10,20]"), text("$[0]")),
    ec("each12", text("[10,20]"), text("$[#-1]")),
    ec("each13", text("{\"a\":1}"), text("$.b")),
    ec("each14", text("{\"a\":1}"), text("bad")),
    ec("each15", text("notjson"), text("$")),
    ec("each16", value.SqlNull, text("$")),
    ec("each17", blob_hex("00"), text("$")),
    ec("each18", text("null"), text("$")),
    ec("each19", text("\"hi\""), text("$")),
    ec("each20", text("[1e308,9223372036854775808]"), text("$")),
    ec("each21", text("{\"a\":1}"), value.SqlNull),
    ec("each22", text("{\"é\":[1]}"), text("$")),
    ec("each23", text("{\"a\":[1,2]}"), text("$\"a\"")),
  ]
}

pure make_docs() -> List[GenNode] {
  var state = 20261225
  var docs: List[GenNode] = []
  var i = 0
  while i < 250 {
    let json5 = (i % 3) != 0
    let generated = gen_node(state, 0, json5, b"$")
    state = generated.state
    docs += [generated]
    i += 1
  }
  docs
}

pure generated_cases(docs: List[GenNode], seed_in: Int) -> List[Case] {
  var state = seed_in
  var cases: List[Case] = []
  var doc_index = 0
  for doc in docs {
    let doc_value = value.SqlText(doc.body)
    cases += [c(f"doc{doc_index}_json", "json", [doc_value])]
    cases += [c(f"doc{doc_index}_type", "json_type", [doc_value])]
    cases += [c(f"doc{doc_index}_valid1", "json_valid", [doc_value, value.SqlInt(1)])]
    cases += [c(f"doc{doc_index}_valid2", "json_valid", [doc_value, value.SqlInt(2)])]
    cases += [c(f"doc{doc_index}_len", "json_array_length", [doc_value])]
    var pi = 0
    while pi < 3 {
      let pd = draw_below(state, doc.paths.len())
      state = pd.state
      let pv = value.SqlText(doc.paths[pd.value])
      cases += [c(f"doc{doc_index}_extract{pi}", "json_extract", [doc_value, pv])]
      cases += [c(f"doc{doc_index}_typep{pi}", "json_type", [doc_value, pv])]
      cases += [c(f"doc{doc_index}_lenp{pi}", "json_array_length", [doc_value, pv])]
      cases += [c(f"doc{doc_index}_arrow{pi}", "->", [doc_value, pv])]
      cases += [c(f"doc{doc_index}_arrowtext{pi}", "->>", [doc_value, pv])]
      pi += 1
    }
    let rp1 = gen_path(state)
    state = rp1.state
    let pv1 = value.SqlText(rp1.path)
    cases += [c(f"doc{doc_index}_extract_r", "json_extract", [doc_value, pv1])]
    cases += [c(f"doc{doc_index}_type_r", "json_type", [doc_value, pv1])]
    cases += [c(f"doc{doc_index}_len_r", "json_array_length", [doc_value, pv1])]
    cases += [c(f"doc{doc_index}_arrow_r", "->", [doc_value, pv1])]
    cases += [c(f"doc{doc_index}_arrowtext_r", "->>", [doc_value, pv1])]
    let rp2 = gen_path(state)
    state = rp2.state
    let pv2 = value.SqlText(rp2.path)
    cases += [c(f"doc{doc_index}_remove_r", "json_remove", [doc_value, pv2])]
    let gv = gen_value(state)
    state = gv.state
    cases += [c(f"doc{doc_index}_set_r", "json_set", [doc_value, pv2, gv.v])]
    cases += [c(f"doc{doc_index}_remove_valid", "json_remove", [doc_value, value.SqlText(doc.paths[0])])]
    doc_index += 1
  }
  var pair_index = 0
  while pair_index + 1 < docs.len() {
    let first = docs[pair_index]
    let second = docs[pair_index + 1]
    cases += [c(f"patch{pair_index}", "json_patch", [value.SqlText(first.body), value.SqlText(second.body)])]
    pair_index += 2
  }
  cases
}


pure merge_counts(total: Counts, part: Counts) -> Counts {
  Counts(name: total.name, comparisons: total.comparisons + part.comparisons, mismatches: total.mismatches + part.mismatches)
}

proc sub_call(name: Str, args: List[fn_json.JsonArgument]) -> Result[fn_json.JsonCallResult?, failure.DbError] {
  let facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0)
  fn_json.subtyped_call(name, args, facts)
}

pure sub_unwrap(result: Result[fn_json.JsonCallResult?, failure.DbError]) -> fn_json.JsonCallResult {
  let fallback = fn_json.JsonCallResult(value: value.SqlNull, json: false)
  match result {
    Ok(optional) => optional ?? fallback,
    Err(_) => fallback,
  }
}

proc compare_sub_result(db, label: Str, oracle_sql: Str, native: Result[fn_json.JsonCallResult?, failure.DbError], expected_json: Bool, report_limit: Int) -> Counts {
  var comparisons = 0
  var mismatches = 0
  let oracle = db.query("SELECT " + encode_column_sql("e") + " FROM (SELECT " + oracle_sql + " AS e)", [])
  comparisons += 2
  match oracle {
    Ok(out) => match native {
      Ok(optional) => match optional {
        null => {
          mismatches += 1
          if mismatches <= report_limit { print f"MISMATCH subtype {label}: native missing result" }
        },
        else => {
          let record = optional ?? fn_json.JsonCallResult(value: value.SqlNull, json: false)
          let expected = decode_oracle(out.rows[0])
          if !same_value(record.value, expected) {
            mismatches += 1
            if mismatches <= report_limit {
              print f"MISMATCH subtype {label}: native={show_value(record.value)} sqlite={show_value(expected)}"
            }
          }
          if record.json != expected_json {
            mismatches += 1
            if mismatches <= report_limit {
              print f"MISMATCH subtype {label}: json flag native={record.json} expected={expected_json}"
            }
          }
        },
      },
      Err(failure.DbError.Sql {message}) => {
        mismatches += 1
        if mismatches <= report_limit { print f"MISMATCH subtype {label}: native error {message}" }
      },
      Err(_) => {
        mismatches += 1
        if mismatches <= report_limit { print f"MISMATCH subtype {label}: native unclassified error" }
      },
    },
    Err(err) => {
      mismatches += 1
      if mismatches <= report_limit { print f"MISMATCH subtype {label}: oracle error {oracle_error_message(err.message)}" }
    },
  }
  Counts(name: label, comparisons: comparisons, mismatches: mismatches)
}

proc compare_plain_result(db, label: Str, oracle_sql: Str, native: Result[value.Value?, failure.DbError], report_limit: Int) -> Counts {
  var mismatches = 0
  let oracle = db.query("SELECT " + encode_column_sql("e") + " FROM (SELECT " + oracle_sql + " AS e)", [])
  match oracle {
    Ok(out) => match native {
      Ok(optional) => match optional {
        null => {
          mismatches += 1
          if mismatches <= report_limit { print f"MISMATCH subtype {label}: native missing result" }
        },
        else => {
          let actual = optional ?? value.SqlNull
          let expected = decode_oracle(out.rows[0])
          if !same_value(actual, expected) {
            mismatches += 1
            if mismatches <= report_limit {
              print f"MISMATCH subtype {label}: native={show_value(actual)} sqlite={show_value(expected)}"
            }
          }
        },
      },
      Err(failure.DbError.Sql {message}) => {
        mismatches += 1
        if mismatches <= report_limit { print f"MISMATCH subtype {label}: native error {message}" }
      },
      Err(_) => {
        mismatches += 1
        if mismatches <= report_limit { print f"MISMATCH subtype {label}: native unclassified error" }
      },
    },
    Err(err) => {
      mismatches += 1
      if mismatches <= report_limit { print f"MISMATCH subtype {label}: oracle error {oracle_error_message(err.message)}" }
    },
  }
  Counts(name: label, comparisons: 1, mismatches: mismatches)
}

proc run_subtype_checks(db, report_limit: Int) -> Result[Counts] {
  var total = Counts(name: "subtype", comparisons: 0, mismatches: 0)
  let inner_result = sub_call("json", [fn_json.SqlValue(text("[1,2]"))])
  let inner = sub_unwrap(inner_result)
  total = merge_counts(total, compare_sub_result(db, "json_value", "json('[1,2]')", inner_result, true, report_limit))
  total = merge_counts(total, compare_sub_result(db, "json_array_nested", "json_array(json('[1,2]'))", sub_call("json_array", [fn_json.JsonValue(inner.value)]), true, report_limit))
  total = merge_counts(total, compare_plain_result(db, "json_array_plain", "json_array('[1,2]')", native_call("json_array", [text("[1,2]")]), report_limit))
  total = merge_counts(total, compare_sub_result(db, "json_object_nested", "json_object('a', json('[1,2]'))", sub_call("json_object", [fn_json.SqlValue(text("a")), fn_json.JsonValue(inner.value)]), true, report_limit))
  total = merge_counts(total, compare_sub_result(db, "json_set_nested", "json_set('{}', '$.a', json('[1,2]'))", sub_call("json_set", [fn_json.SqlValue(text("{}")), fn_json.SqlValue(text("$.a")), fn_json.JsonValue(inner.value)]), true, report_limit))
  let extract_result = sub_call("json_extract", [fn_json.SqlValue(text("{\"a\":[1,2]}")), fn_json.SqlValue(text("$.a"))])
  let extract = sub_unwrap(extract_result)
  total = merge_counts(total, compare_sub_result(db, "extract_container", "json_extract('{\"a\":[1,2]}', '$.a')", extract_result, true, report_limit))
  total = merge_counts(total, compare_sub_result(db, "array_of_extract", "json_array(json_extract('{\"a\":[1,2]}', '$.a'))", sub_call("json_array", [fn_json.JsonValue(extract.value)]), true, report_limit))
  let extract_prim_result = sub_call("json_extract", [fn_json.SqlValue(text("{\"a\":\"x\"}")), fn_json.SqlValue(text("$.a"))])
  let extract_prim = sub_unwrap(extract_prim_result)
  total = merge_counts(total, compare_sub_result(db, "extract_primitive", "json_extract('{\"a\":\"x\"}', '$.a')", extract_prim_result, false, report_limit))
  total = merge_counts(total, compare_plain_result(db, "array_of_extract_primitive", "json_array(json_extract('{\"a\":\"x\"}', '$.a'))", native_call("json_array", [extract_prim.value]), report_limit))
  let arrow_result = sub_call("->", [fn_json.SqlValue(text("{\"a\":[1,2]}")), fn_json.SqlValue(text("$.a"))])
  let arrow = sub_unwrap(arrow_result)
  total = merge_counts(total, compare_sub_result(db, "arrow_container", "('{\"a\":[1,2]}' -> '$.a')", arrow_result, true, report_limit))
  total = merge_counts(total, compare_sub_result(db, "array_of_arrow", "json_array('{\"a\":[1,2]}' -> '$.a')", sub_call("json_array", [fn_json.JsonValue(arrow.value)]), true, report_limit))
  let arrow_text_result = sub_call("->>", [fn_json.SqlValue(text("{\"a\":[1,2]}")), fn_json.SqlValue(text("$.a"))])
  let arrow_text = sub_unwrap(arrow_text_result)
  total = merge_counts(total, compare_sub_result(db, "arrow_text_container", "('{\"a\":[1,2]}' ->> '$.a')", arrow_text_result, false, report_limit))
  total = merge_counts(total, compare_plain_result(db, "array_of_arrow_text", "json_array('{\"a\":[1,2]}' ->> '$.a')", native_call("json_array", [arrow_text.value]), report_limit))
  total = merge_counts(total, compare_sub_result(db, "patch_json_flag", "json_patch('{\"a\":1}', '{\"b\":2}')", sub_call("json_patch", [fn_json.SqlValue(text("{\"a\":1}")), fn_json.SqlValue(text("{\"b\":2}"))]), true, report_limit))
  total = merge_counts(total, compare_sub_result(db, "remove_json_flag", "json_remove('{\"a\":1}', '$.a')", sub_call("json_remove", [fn_json.SqlValue(text("{\"a\":1}")), fn_json.SqlValue(text("$.a"))]), true, report_limit))
  total = merge_counts(total, compare_sub_result(db, "type_no_subtype", "json_type('{}')", sub_call("json_type", [fn_json.SqlValue(text("{}"))]), false, report_limit))
  total = merge_counts(total, compare_sub_result(db, "length_no_subtype", "json_array_length('[1]')", sub_call("json_array_length", [fn_json.SqlValue(text("[1]"))]), false, report_limit))
  total = merge_counts(total, compare_sub_result(db, "valid_no_subtype", "json_valid('{}')", sub_call("json_valid", [fn_json.SqlValue(text("{}"))]), false, report_limit))
  total = merge_counts(total, compare_sub_result(db, "object_json_flag", "json_object('a', 1)", sub_call("json_object", [fn_json.SqlValue(text("a")), fn_json.SqlValue(value.SqlInt(1))]), true, report_limit))
  Ok(total)
}

proc run_unsupported_checks() -> Result[Counts] {
  let names = ["json_insert", "json_replace", "json_array_insert", "json_quote", "json_error_position", "json_pretty", "jsonb", "jsonb_array", "jsonb_extract", "jsonb_insert", "jsonb_object", "jsonb_patch", "jsonb_remove", "jsonb_replace", "jsonb_set"]
  let no_args: List[relation.Operand] = []
  let facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0)
  var comparisons = 0
  var mismatches = 0
  for name in names {
    comparisons += 1
    match fn_json.call(name, no_args, facts) {
      Err(failure.DbError.Unsupported {feature, message}) => {
        if feature == "" or message == "" {
          mismatches += 1
          print f"UNSUPPORTED CHECK FAILED {name}: empty feature or message"
        }
      },
      Ok(_) => {
        mismatches += 1
        print f"UNSUPPORTED CHECK FAILED {name}: returned Ok"
      },
      Err(_) => {
        mismatches += 1
        print f"UNSUPPORTED CHECK FAILED {name}: wrong error kind"
      },
    }
  }
  Ok(Counts(name: "unsupported", comparisons: comparisons, mismatches: mismatches))
}

pure depth_cases() -> List[Case] {
  let open1000 = "[".repeat(1000) ?? ""
  let close1000 = "]".repeat(1000) ?? ""
  let deep1000 = open1000 + close1000
  let deep1001 = "[" + deep1000 + "]"
  let nested = "{\"a\":".repeat(1000) ?? ""
  let nested_close = "}".repeat(1000) ?? ""
  let nested_doc = nested + "1" + nested_close
  let path999 = "$" + (".a".repeat(999) ?? "")
  let path1000 = "$" + (".a".repeat(1000) ?? "")
  [
    c("depth1000_json", "json", [text(deep1000)]),
    c("depth1001_json", "json", [text(deep1001)]),
    c("depth1000_valid1", "json_valid", [text(deep1000), value.SqlInt(1)]),
    c("depth1001_valid2", "json_valid", [text(deep1001), value.SqlInt(2)]),
    c("path999_extract", "json_extract", [text(nested_doc), text(path999)]),
    c("path1000_extract", "json_extract", [text(nested_doc), text(path1000)]),
  ]
}

pure jsonb_cases(blob: Bytes) -> List[Case] {
  let item = value.SqlBlob(blob)
  [
    c("jb_json", "json", [item]),
    c("jb_type", "json_type", [item]),
    c("jb_extract_a", "json_extract", [item, text("$.a")]),
    c("jb_extract_b", "json_extract", [item, text("$.b")]),
    c("jb_extract_cd", "json_extract", [item, text("$.c.d")]),
    c("jb_len", "json_array_length", [item, text("$.a")]),
    c("jb_valid1", "json_valid", [item, value.SqlInt(1)]),
    c("jb_valid4", "json_valid", [item, value.SqlInt(4)]),
    c("jb_valid8", "json_valid", [item, value.SqlInt(8)]),
    c("jb_valid12", "json_valid", [item, value.SqlInt(12)]),
    c("jb_set", "json_set", [item, text("$.a[#]"), value.SqlInt(3)]),
    c("jb_remove", "json_remove", [item, text("$.b")]),
    c("jb_patch", "json_patch", [item, text("{\"b\":7}")]),
    c("jb_array", "json_array", [item]),
    c("jb_object", "json_object", [text("k"), item]),
    c("jb_arrow", "->>", [item, text("$.c.d")]),
  ]
}

proc main() {
  let db = sqlite.memory()?
  let version_rows = db.query("SELECT sqlite_version()", [])?
  var sqlite_version = ""
  for row in version_rows.rows { sqlite_version = cell_string(row[0]) }
  print f"sqlite_version={sqlite_version}"
  if sqlite_version != "3.54.1" {
    print "JSON REFERENCE FAILED: SQLite 3.54.1 is the oracle"
    exit 1
  }

  var totals = Counts(name: "total", comparisons: 0, mismatches: 0)
  let fixed = run_cases(db, "fixed", fixed_cases(), 8)?
  print f"fixed: comparisons={fixed.comparisons} mismatches={fixed.mismatches}"
  totals = merge_counts(totals, fixed)

  let docs = make_docs()
  let generated = generated_cases(docs, 1357911)
  let generated_result = run_cases(db, "generated", generated, 8)?
  print f"generated: comparisons={generated_result.comparisons} mismatches={generated_result.mismatches}"
  totals = merge_counts(totals, generated_result)

  let jsonb_rows = db.query("SELECT jsonb('{\"a\":[1,2],\"b\":\"x\",\"c\":{\"d\":true}}')", [])?
  let blob_cell: Any = jsonb_rows.rows[0][0]
  var jsonb_blob = b""
  if blob_cell is Bytes { jsonb_blob = blob_cell }
  print f"jsonb_blob_bytes={jsonb_blob.len()}"
  let jsonb_result = run_cases(db, "jsonb", jsonb_cases(jsonb_blob), 8)?
  print f"jsonb: comparisons={jsonb_result.comparisons} mismatches={jsonb_result.mismatches}"
  totals = merge_counts(totals, jsonb_result)

  let depth_result = run_cases(db, "depth", depth_cases(), 8)?
  print f"depth: comparisons={depth_result.comparisons} mismatches={depth_result.mismatches}"
  totals = merge_counts(totals, depth_result)

  var many_args: List[value.Value] = [text("{}")]
  var many_i = 0
  while many_i < 1000 {
    many_args += [text("$")]
    many_i += 1
  }
  let too_many_result = run_cases(db, "arglimit", [c("too_many_args", "json_extract", many_args)], 8)?
  print f"arglimit: comparisons={too_many_result.comparisons} mismatches={too_many_result.mismatches}"
  totals = merge_counts(totals, too_many_result)

  var each_cases = fixed_each_cases()
  let generated_each_limit = if docs.len() < 45 { docs.len() } else { 45 }
  var each_seed = 24680
  var ei = 0
  while ei < generated_each_limit {
    let doc = docs[ei]
    each_cases += [ec(f"gen_each{ei}", value.SqlText(doc.body), text("$"))]
    let pd = draw_below(each_seed, doc.paths.len())
    each_seed = pd.state
    each_cases += [ec(f"gen_each{ei}_p", value.SqlText(doc.body), value.SqlText(doc.paths[pd.value]))]
    ei += 1
  }
  each_cases += [ec("jb_each_root", value.SqlBlob(jsonb_blob), text("$"))]
  each_cases += [ec("jb_each_a", value.SqlBlob(jsonb_blob), text("$.a"))]
  let each_result = run_each_cases(db, "each", each_cases, 8)?
  print f"each: comparisons={each_result.comparisons} mismatches={each_result.mismatches}"
  totals = merge_counts(totals, each_result)

  let subtype_result = run_subtype_checks(db, 8)?
  print f"subtype: comparisons={subtype_result.comparisons} mismatches={subtype_result.mismatches}"
  totals = merge_counts(totals, subtype_result)

  let unsupported = run_unsupported_checks()?
  print f"unsupported: checks={unsupported.comparisons} failures={unsupported.mismatches}"
  totals = merge_counts(totals, unsupported)

  let facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0)
  let no_args: List[relation.Operand] = []
  var unknown_ok = false
  match fn_json.call("json_missing", no_args, facts) {
    Ok(optional) => match optional {
      null => unknown_ok = true,
      else => (),
    },
    Err(_) => (),
  }
  print f"unknown_function: ok={unknown_ok}"

  let negative_comparisons = 1
  var negative_mismatches = 0
  if !same_value(text("[1,2]"), text("[1,3]")) { negative_mismatches = 1 }
  print f"negative_control: comparisons={negative_comparisons} mismatches={negative_mismatches}"
  if negative_mismatches != 1 {
    print "JSON REFERENCE FAILED: deliberately wrong expectation was not caught"
    exit 1
  }

  print f"total: comparisons={totals.comparisons} mismatches={totals.mismatches} generated={generated_result.comparisons} unsupported_checks={unsupported.comparisons} unsupported_failures={unsupported.mismatches}"
  db.close()?
  if totals.comparisons == 0 {
    print "JSON REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if generated_result.comparisons < 5000 {
    print f"JSON REFERENCE FAILED: only {generated_result.comparisons} generated comparisons"
    exit 1
  }
  if totals.mismatches > 0 {
    print "JSON REFERENCE FAILED"
    exit 1
  }
  if unsupported.mismatches > 0 or !unknown_ok {
    print "JSON REFERENCE FAILED: unsupported or unknown function checks"
    exit 1
  }
}
