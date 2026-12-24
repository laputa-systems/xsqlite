use src.contracts.value
use src.contracts.failure
use src.rel.value.number
use src.rel.value.affinity
use src.rel.value.compare
use src.rel.value.arithmetic

type DbParameter = Union[Int, Float, Str, Bytes, Bool]?
type SqlCell = Union[Int, Float, Str, Bytes]?
type Piece = {expr: Str, params: List[DbParameter]}
type Case = {expr: Str, params: List[DbParameter], expected: value.Value}
type Counts = {name: Str, cases: Int, mismatches: Int}
type CollationSpec = {name: Str, kind: value.Collation}

pure real_is_infinite(real_value: Float) -> Bool {
  if number.real_is_nan(real_value) { return false }
  let data = bytes.pack_float(real_value, "binary64", "big") ?? b""
  let first = ((data.byte_at(0) ?? 0).word_shl(8)).word_or(data.byte_at(1) ?? 0)
  first.word_and(32752) == 32752
}

pure hex_digit(code: Int) -> Int {
  if code >= 48 and code <= 57 { return code - 48 }
  if code >= 97 and code <= 102 { return code - 87 }
  0
}

pure decode_hex(text: Str) -> Bytes {
  var result: List[Int] = []
  var i = 0
  let n = text.byte_len()
  while i + 1 < n {
    let high = hex_digit(text.byte_at(i) ?? 0)
    let low = hex_digit(text.byte_at(i + 1) ?? 0)
    result += [high * 16 + low]
    i += 2
  }
  bytes.from_ints(result) ?? b""
}

pure piece(input: value.Value) -> Piece {
  match input {
    value.SqlNull => Piece(expr: "NULL", params: [])
    value.SqlInt(integer) => {
      var params: List[DbParameter] = [integer]
      Piece(expr: "?", params: params)
    }
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) {
        return Piece(expr: "NULL", params: [])
      }
      if real_is_infinite(real_value) {
        if real_value < 0.0 { return Piece(expr: "(-1e400)", params: []) }
        return Piece(expr: "(1e400)", params: [])
      }
      var params: List[DbParameter] = [real_value]
      Piece(expr: "?", params: params)
    }
    value.SqlText(data) => {
      let hex = data.hex()
      Piece(expr: f"(+CAST(X'{hex}' AS TEXT))", params: [])
    }
    value.SqlBlob(data) => {
      let hex = data.hex()
      Piece(expr: f"X'{hex}'", params: [])
    }
  }
}

pure binary_case(op: Str, left: value.Value, right: value.Value, expected: value.Value) -> Case {
  let l = piece(left)
  let r = piece(right)
  let params: List[DbParameter] = [@l.params, @r.params]
  let expr = f"(({l.expr}) {op} ({r.expr}))"
  Case(expr: expr, params: params, expected: expected)
}

pure unary_case(template: Str, input: value.Value, expected: value.Value) -> Case {
  let p = piece(input)
  let expr = f"{template}({p.expr})"
  Case(expr: expr, params: p.params, expected: expected)
}

pure cell_string(cell: SqlCell) -> Str {
  let dynamic: Any = cell
  if dynamic is Str { return dynamic }
  ""
}

pure cell_value(cell: SqlCell) -> value.Value {
  if cell == null { return value.SqlNull }
  let dynamic: Any = cell
  if dynamic is Int { return value.SqlInt(dynamic) }
  if dynamic is Float { return value.SqlReal(dynamic) }
  if dynamic is Str { return value.SqlText(bytes.from_text(dynamic)) }
  if dynamic is Bytes { return value.SqlBlob(dynamic) }
  value.SqlNull
}

pure oracle_row(row: List[SqlCell]) -> value.Value {
  let kind = cell_string(row[1])
  if kind == "null" { return value.SqlNull }
  if kind == "integer" { return cell_value(row[2]) }
  if kind == "real" {
    let cell = row[2]
    let dynamic: Any = cell
    if dynamic is Float { return value.SqlReal(dynamic) }
    let extra = cell_string(row[3])
    if extra == "-Inf" { return value.SqlReal(number.parse_real_text(bytes.from_text("-1e400")).value) }
    return value.SqlReal(number.parse_real_text(bytes.from_text("1e400")).value)
  }
  if kind == "text" { return value.SqlText(decode_hex(cell_string(row[3]))) }
  if kind == "blob" { return value.SqlBlob(decode_hex(cell_string(row[3]))) }
  value.SqlNull
}

pure real_bits(value_in: Float) -> Bytes {
  bytes.pack_float(value_in, "binary64", "big") ?? b""
}

pure same_value(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right { value.SqlNull => true, else => false }
    value.SqlInt(li) => match right {
      value.SqlInt(ri) => li == ri
      else => false
    }
    value.SqlReal(lr) => match right {
      value.SqlReal(rr) => real_bits(lr) == real_bits(rr)
      else => false
    }
    value.SqlText(ld) => match right {
      value.SqlText(rd) => ld == rd
      else => false
    }
    value.SqlBlob(ld) => match right {
      value.SqlBlob(rd) => ld == rd
      else => false
    }
  }
}

pure show_value(v: value.Value) -> Str {
  match v {
    value.SqlNull => "NULL"
    value.SqlInt(integer) => f"INT:{integer}"
    value.SqlReal(real_value) => {
      let hex = (bytes.pack_float(real_value, "binary64", "big") ?? b"").hex()
      f"REAL:{hex}"
    }
    value.SqlText(data) => {
      let hex = data.hex()
      f"TEXT:{hex}"
    }
    value.SqlBlob(data) => {
      let hex = data.hex()
      f"BLOB:{hex}"
    }
  }
}

pure truth_value(truth: value.Truth) -> value.Value {
  match truth {
    value.IsTrue => value.SqlInt(1)
    value.IsFalse => value.SqlInt(0)
    value.IsUnknown => value.SqlNull
  }
}

proc run_cases(name: Str, cases: List[Case], report_limit: Int) -> Result[Counts] {
  let db = sqlite.memory()?
  var mismatches = 0
  var reported = 0
  var start = 0
  let total = cases.len()
  let batch = 200
  while start < total {
    let end = if start + batch < total { start + batch } else { total }
    var sql = "WITH batch(id, e) AS (VALUES "
    var params: List[DbParameter] = []
    var i = start
    while i < end {
      if i > start { sql += "," }
      let current = cases[i]
      sql += f"({i - start + 1}, {current.expr})"
      var p = 0
      while p < current.params.len() {
        params += [current.params[p]]
        p += 1
      }
      i += 1
    }
    sql += ") SELECT id, typeof(e), CASE typeof(e) WHEN 'integer' THEN e WHEN 'real' THEN CASE WHEN (e > 1.7976931348623157e308 OR e < -1.7976931348623157e308) THEN NULL ELSE e END ELSE NULL END, CASE typeof(e) WHEN 'text' THEN lower(hex(CAST(e AS BLOB))) WHEN 'blob' THEN lower(hex(e)) WHEN 'real' THEN CASE WHEN (e > 1.7976931348623157e308 OR e < -1.7976931348623157e308) THEN CAST(e AS TEXT) ELSE '' END ELSE '' END FROM batch ORDER BY id"
    let out = db.query(sql, params)?
    var row_index = 0
    while row_index < out.rows.len() {
      let expected = cases[start + row_index].expected
      let actual = oracle_row(out.rows[row_index])
      if !same_value(expected, actual) {
        mismatches += 1
        if reported < report_limit {
          reported += 1
          let expr = cases[start + row_index].expr
          let want = show_value(expected)
          let got = show_value(actual)
          print f"MISMATCH {name} case={start + row_index} want={want} got={got} expr={expr}"
        }
      }
      row_index += 1
    }
    start = end
  }
  db.close()?
  Ok(Counts(name: name, cases: total, mismatches: mismatches))
}

pure arithmetic_case(op: Int, left: value.Value, right: value.Value) -> Case {
  match op {
    0 => binary_case("+", left, right, arithmetic.add(left, right))
    1 => binary_case("-", left, right, arithmetic.subtract(left, right))
    2 => binary_case("*", left, right, arithmetic.multiply(left, right))
    3 => binary_case("/", left, right, arithmetic.divide(left, right))
    else => binary_case("%", left, right, arithmetic.remainder(left, right))
  }
}

pure bit_case(op: Int, left: value.Value, right: value.Value) -> Case {
  match op {
    0 => binary_case("&", left, right, arithmetic.bit_and(left, right))
    1 => binary_case("|", left, right, arithmetic.bit_or(left, right))
    2 => binary_case("<<", left, right, arithmetic.shift_left(left, right))
    else => binary_case(">>", left, right, arithmetic.shift_right(left, right))
  }
}

pure logical_case(op: Int, left: value.Value, right: value.Value) -> Case {
  if op == 0 {
    let expected = truth_value(arithmetic.and_truth(arithmetic.truth_of(left), arithmetic.truth_of(right)))
    return binary_case("AND", left, right, expected)
  }
  let expected = truth_value(arithmetic.or_truth(arithmetic.truth_of(left), arithmetic.truth_of(right)))
  binary_case("OR", left, right, expected)
}

pure comparison_operator(op: Int) -> compare.Comparison {
  match op {
    0 => compare.Less
    1 => compare.LessEqual
    2 => compare.Greater
    3 => compare.GreaterEqual
    4 => compare.Equal
    else => compare.NotEqual
  }
}

pure comparison_symbol(op: Int) -> Str {
  match op {
    0 => "<"
    1 => "<="
    2 => ">"
    3 => ">="
    4 => "="
    else => "!="
  }
}

pure comparison_case(op: Int, collation_name: Str, collation: value.Collation, left: value.Value, right: value.Value) -> Case {
  let l = piece(left)
  let r = piece(right)
  let params: List[DbParameter] = [@l.params, @r.params]
  let symbol = comparison_symbol(op)
  var expr = ""
  if collation_name == "" {
    expr = f"(({l.expr}) {symbol} ({r.expr}))"
  } else {
    expr = f"((({l.expr}) COLLATE {collation_name}) {symbol} ({r.expr}))"
  }
  let expected = truth_value(compare.compare_truth(comparison_operator(op), left, right, collation))
  Case(expr: expr, params: params, expected: expected)
}

pure is_case(negated: Bool, collation_name: Str, collation: value.Collation, left: value.Value, right: value.Value) -> Case {
  let l = piece(left)
  let r = piece(right)
  let params: List[DbParameter] = [@l.params, @r.params]
  let symbol = if negated { "IS NOT" } else { "IS" }
  var expr = ""
  if collation_name == "" {
    expr = f"(({l.expr}) {symbol} ({r.expr}))"
  } else {
    expr = f"((({l.expr}) COLLATE {collation_name}) {symbol} ({r.expr}))"
  }
  let holds = compare.is_equal(left, right, collation)
  let answer = if negated { !holds } else { holds }
  let expected = if answer { value.SqlInt(1) } else { value.SqlInt(0) }
  Case(expr: expr, params: params, expected: expected)
}

pure cast_case(declared: Str, input: value.Value) -> Case {
  let p = piece(input)
  let expr = f"CAST(({p.expr}) AS {declared})"
  let expected = match affinity.cast_value(input, bytes.from_text(declared)) {
    Ok(result) => result
    Err(_) => value.SqlNull
  }
  Case(expr: expr, params: p.params, expected: expected)
}

pure truth_case(input: value.Value, negate_value: Bool) -> Case {
  let p = piece(input)
  var expr = f"NOT ({p.expr})"
  var expected = truth_value(arithmetic.not_truth(arithmetic.truth_of(input)))
  if !negate_value {
    expr = f"NOT (NOT ({p.expr}))"
    expected = truth_value(arithmetic.truth_of(input))
  }
  Case(expr: expr, params: p.params, expected: expected)
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure float_from_bits_script(bits: Int) -> Float {
  let data = bytes.from_ints([
    bits.word_shr(56).word_and(255), bits.word_shr(48).word_and(255),
    bits.word_shr(40).word_and(255), bits.word_shr(32).word_and(255),
    bits.word_shr(24).word_and(255), bits.word_shr(16).word_and(255),
    bits.word_shr(8).word_and(255), bits.word_and(255),
  ]) ?? b""
  bytes.unpack_float(data, 0, "binary64", "big") ?? 0.0
}

type Draw = {value: value.Value, state: Int}

pure draw_random(state_in: Int) -> Draw {
  var state = next_random(state_in)
  let kind = state % 5
  state = next_random(state)
  if kind == 0 { return Draw(value: value.SqlNull, state: state) }
  if kind == 1 {
    let high = next_random(state)
    state = next_random(high)
    let low = next_random(state)
    let bits = high.word_shl(33).word_or(low)
    return Draw(value: value.SqlInt(bits), state: low)
  }
  if kind == 2 {
    var high = next_random(state)
    var low = next_random(high)
    var bits = high.word_shl(33).word_or(low)
    while bits.word_shr(52).word_and(2047) == 2047 {
      high = next_random(low)
      low = next_random(high)
      bits = high.word_shl(33).word_or(low)
    }
    return Draw(value: value.SqlReal(float_from_bits_script(bits)), state: low)
  }
  if kind == 3 {
    let length = state % 10
    var data: List[Int] = []
    var i = 0
    let alphabet = "0123456789.eE+- abcxyz"
    while i < length {
      state = next_random(state)
      let pick = state % 21
      if pick == 20 {
        data += [255]
      } else {
        let code = alphabet.byte_at(pick) ?? 48
        data += [code]
      }
      i += 1
    }
    return Draw(value: value.SqlText(bytes.from_ints(data) ?? b""), state: state)
  }
  let length = state % 8
  var data: List[Int] = []
  var i = 0
  while i < length {
    state = next_random(state)
    data += [state % 256]
    i += 1
  }
  Draw(value: value.SqlBlob(bytes.from_ints(data) ?? b""), state: state)
}

pure storage_affinity(column: Int) -> value.Affinity {
  match column {
    0 => value.TextAffinity
    1 => value.NumericAffinity
    2 => value.IntegerAffinity
    3 => value.RealAffinity
    4 => value.BlobAffinity
    5 => value.BlobAffinity
    6 => value.RealAffinity
    else => value.TextAffinity
  }
}

proc run_storage_affinity(values: List[value.Value], report_limit: Int) -> Result[Counts] {
  let db = sqlite.memory()?
  let _created = db.execute("CREATE TABLE aff(c0 TEXT, c1 NUMERIC, c2 INTEGER, c3 REAL, c4 BLOB, c5, c6 DOUBLE, c7 CHARACTER(5))", [])?
  var insert_sql = "INSERT INTO aff VALUES "
  var params: List[DbParameter] = []
  var i = 0
  while i < values.len() {
    if i > 0 { insert_sql += "," }
    let p = piece(values[i])
    var token = p.expr
    if p.params.len() == 1 {
      params += [p.params[0]]
      token = f"?{params.len()}"
    }
    var row = "("
    var col = 0
    while col < 8 {
      if col > 0 { row += "," }
      row += token
      col += 1
    }
    row += ")"
    insert_sql += row
    i += 1
  }
  let _inserted = db.execute(insert_sql, params)?
  var columns = "rowid"
  let maximum = "1.7976931348623157e308"
  var c = 0
  while c < 8 {
    let name = f"c{c}"
    columns += f", typeof({name}), CASE typeof({name}) WHEN 'integer' THEN {name} WHEN 'real' THEN CASE WHEN ({name} > {maximum} OR {name} < -{maximum}) THEN NULL ELSE {name} END ELSE NULL END, CASE typeof({name}) WHEN 'text' THEN lower(hex(CAST({name} AS BLOB))) WHEN 'blob' THEN lower(hex({name})) WHEN 'real' THEN CASE WHEN ({name} > {maximum} OR {name} < -{maximum}) THEN CAST({name} AS TEXT) ELSE '' END ELSE '' END"
    c += 1
  }
  let out = db.query(f"SELECT {columns} FROM aff ORDER BY rowid", [])?
  db.close()?
  var mismatches = 0
  var reported = 0
  var row_index = 0
  while row_index < out.rows.len() {
    let row = out.rows[row_index]
    let input = values[row_index]
    var col = 0
    while col < 8 {
      let base = 1 + col * 3
      let projected: List[SqlCell] = [row[0], row[base], row[base + 1], row[base + 2]]
      let actual = oracle_row(projected)
      let expected = affinity.apply_for_storage(storage_affinity(col), input)
      if !same_value(expected, actual) {
        mismatches += 1
        if reported < report_limit {
          reported += 1
          let want = show_value(expected)
          let got = show_value(actual)
          print f"MISMATCH storage_affinity row={row_index} column={col} want={want} got={got}"
        }
      }
      col += 1
    }
    row_index += 1
  }
  Ok(Counts(name: "storage_affinity", cases: out.rows.len() * 8, mismatches: mismatches))
}

proc run_comparison_affinity(values: List[value.Value], probes: List[value.Value], report_limit: Int) -> Result[Counts] {
  let db = sqlite.memory()?
  let _created = db.execute("CREATE TABLE cmp(c0 TEXT, c1 NUMERIC, c2 INTEGER, c3 REAL, c4 BLOB)", [])?
  var insert_sql = "INSERT INTO cmp VALUES "
  var params: List[DbParameter] = []
  var i = 0
  while i < values.len() {
    if i > 0 { insert_sql += "," }
    let p = piece(values[i])
    var token = p.expr
    if p.params.len() == 1 {
      params += [p.params[0]]
      token = f"?{params.len()}"
    }
    insert_sql += f"({token},{token},{token},{token},{token})"
    i += 1
  }
  let _inserted = db.execute(insert_sql, params)?
  var probe_exprs: List[Str] = []
  var probe_params: List[DbParameter] = []
  var probe_setup = 0
  while probe_setup < probes.len() {
    let p = piece(probes[probe_setup])
    if p.params.len() == 1 {
      probe_params += [p.params[0]]
      probe_exprs += [f"?{probe_params.len()}"]
    } else {
      probe_exprs += [p.expr]
    }
    probe_setup += 1
  }
  var total = 0
  var mismatches = 0
  var reported = 0
  var op = 0
  while op < 6 {
    let symbol = comparison_symbol(op)
    var columns = "rowid"
    var probe_index = 0
    while probe_index < probes.len() {
      var col = 0
      while col < 5 {
        columns += f", c{col} {symbol} ({probe_exprs[probe_index]})"
        col += 1
      }
      probe_index += 1
    }
    let out = db.query(f"SELECT {columns} FROM cmp ORDER BY rowid", probe_params)?
    var row_index = 0
    while row_index < out.rows.len() {
      let row = out.rows[row_index]
      let input = values[row_index]
      var probe_index2 = 0
      while probe_index2 < probes.len() {
        let probe = probes[probe_index2]
        var col = 0
        while col < 5 {
          let cell_index = 1 + probe_index2 * 5 + col
          let actual = cell_value(row[cell_index])
          let column_value = affinity.apply_for_storage(storage_affinity(col), input)
          let expected_truth = compare.compare_truth_with_affinity(storage_affinity(col), comparison_operator(op), column_value, probe, value.Binary)
          let expected = truth_value(expected_truth)
          total += 1
          if !same_value(expected, actual) {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              let want = show_value(expected)
              let got = show_value(actual)
              print f"MISMATCH comparison_affinity column={col} op={op} probe={probe_index2} row={row_index} want={want} got={got}"
            }
          }
          col += 1
        }
        probe_index2 += 1
      }
      row_index += 1
    }
    op += 1
  }
  var columns_is = "rowid"
  var pi = 0
  while pi < probes.len() {
    var col = 0
    while col < 5 {
      columns_is += f", c{col} IS ({probe_exprs[pi]})"
      col += 1
    }
    pi += 1
  }
  let out_is = db.query(f"SELECT {columns_is} FROM cmp ORDER BY rowid", probe_params)?
  var ri = 0
  while ri < out_is.rows.len() {
    let row = out_is.rows[ri]
    let input = values[ri]
    var pi2 = 0
    while pi2 < probes.len() {
      let probe = probes[pi2]
      var col = 0
      while col < 5 {
        let cell_index = 1 + pi2 * 5 + col
        let actual = cell_value(row[cell_index])
        let column_value = affinity.apply_for_storage(storage_affinity(col), input)
        let holds = compare.is_equal_with_affinity(storage_affinity(col), column_value, probe, value.Binary)
        let expected = if holds { value.SqlInt(1) } else { value.SqlInt(0) }
        total += 1
        if !same_value(expected, actual) {
          mismatches += 1
          if reported < report_limit {
            reported += 1
            let want = show_value(expected)
            let got = show_value(actual)
            print f"MISMATCH comparison_affinity_is column={col} probe={pi2} row={ri} want={want} got={got}"
          }
        }
        col += 1
      }
      pi2 += 1
    }
    ri += 1
  }
  db.close()?
  Ok(Counts(name: "comparison_affinity", cases: total, mismatches: mismatches))
}

proc run_strict_checks(values: List[value.Value], report_limit: Int) -> Result[Counts] {
  let db = sqlite.memory()?
  let declared_types = ["INT", "INTEGER", "REAL", "TEXT", "BLOB", "ANY"]
  var table_index = 0
  while table_index < declared_types.len() {
    let declared = declared_types[table_index]
    let _created = db.execute(f"CREATE TABLE s{table_index}(a {declared}) STRICT", [])?
    table_index += 1
  }
  var total = 0
  var mismatches = 0
  var reported = 0
  var value_index = 0
  let maximum = "1.7976931348623157e308"
  while value_index < values.len() {
    let input = values[value_index]
    var declared_index = 0
    while declared_index < declared_types.len() {
      let declared = declared_types[declared_index]
      let table = f"s{declared_index}"
      let expected = affinity.strict_check(bytes.from_text(declared), input)
      let p = piece(input)
      let inserted = db.execute(f"INSERT INTO {table} VALUES ({p.expr})", p.params)
      total += 1
      match expected {
        Ok(expected_value) => match inserted {
          Ok(_) => {
            let query = f"SELECT typeof(a), CASE typeof(a) WHEN 'integer' THEN a WHEN 'real' THEN CASE WHEN (a > {maximum} OR a < -{maximum}) THEN NULL ELSE a END ELSE NULL END, CASE typeof(a) WHEN 'text' THEN lower(hex(CAST(a AS BLOB))) WHEN 'blob' THEN lower(hex(a)) WHEN 'real' THEN CASE WHEN (a > {maximum} OR a < -{maximum}) THEN CAST(a AS TEXT) ELSE '' END ELSE '' END FROM {table}"
            let out = db.query(query, [])?
            let row = out.rows[0]
            let projected: List[SqlCell] = [null, row[0], row[1], row[2]]
            let actual = oracle_row(projected)
            let _deleted = db.execute(f"DELETE FROM {table}", [])?
            if !same_value(expected_value, actual) {
              mismatches += 1
              if reported < report_limit {
                reported += 1
                let want = show_value(expected_value)
                let got = show_value(actual)
                print f"MISMATCH strict_accepted declared={declared} value={value_index} want={want} got={got}"
              }
            }
          }
          Err(e) => {
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"MISMATCH strict_accepted declared={declared} value={value_index} sqlite_error={e.message}"
            }
          }
        }
        Err(error_value) => match inserted {
          Ok(_) => {
            let _deleted = db.execute(f"DELETE FROM {table}", [])?
            mismatches += 1
            if reported < report_limit {
              reported += 1
              print f"MISMATCH strict_rejected declared={declared} value={value_index} sqlite_accepted"
            }
          }
          Err(_) => {
            let code = failure.result_code(error_value)
            if code.extended != 3091 {
              mismatches += 1
              if reported < report_limit {
                reported += 1
                print f"MISMATCH strict_error declared={declared} value={value_index} extended={code.extended}"
              }
            }
          }
        }
      }
      declared_index += 1
    }
    value_index += 1
  }
  db.close()?
  Ok(Counts(name: "strict_checks", cases: total, mismatches: mismatches))
}

proc main() {
  let positive_infinity = number.parse_real_text(bytes.from_text("1e400")).value
let negative_infinity = number.parse_real_text(bytes.from_text("-1e400")).value
let nan_value = bytes.unpack_float(bytes.from_ints([127, 248, 0, 0, 0, 0, 0, 0])?, 0, "binary64", "big")?

let boundary: List[value.Value] = [
  value.SqlNull,
  value.SqlInt(0), value.SqlInt(1), value.SqlInt(-1), value.SqlInt(2), value.SqlInt(-2),
  value.SqlInt(10), value.SqlInt(255), value.SqlInt(256), value.SqlInt(1024),
  value.SqlInt(9223372036854775807), value.SqlInt(-9223372036854775807 - 1),
  value.SqlInt(9007199254740992), value.SqlInt(9007199254740993), value.SqlInt(9007199254740991),
  value.SqlInt(-9007199254740993), value.SqlInt(140737488355327), value.SqlInt(140737488355328),
  value.SqlInt(2147483647), value.SqlInt(-2147483648), value.SqlInt(3037000499), value.SqlInt(-3037000500),
  value.SqlReal(0.0), value.SqlReal(-0.0), value.SqlReal(1.0), value.SqlReal(-1.0),
  value.SqlReal(0.5), value.SqlReal(-0.5), value.SqlReal(2.5), value.SqlReal(1e100), value.SqlReal(-1e100),
  value.SqlReal(1e-100), value.SqlReal(9007199254740992.0), value.SqlReal(9007199254740994.0),
  value.SqlReal(9223372036854775808.0), value.SqlReal(-9223372036854775808.0),
  value.SqlReal(9223372036854774784.0), value.SqlReal(1.7976931348623157e308),
  value.SqlReal(5e-324), value.SqlReal(-5e-324), value.SqlReal(2.2250738585072014e-308),
  value.SqlReal(49.47), value.SqlReal(0.1), value.SqlReal(3.141592653589793),
  value.SqlReal(positive_infinity), value.SqlReal(negative_infinity), value.SqlReal(nan_value),
  value.SqlText(b""), value.SqlText(b"0"), value.SqlText(b"1"), value.SqlText(b"-1"),
  value.SqlText(b" 12 "), value.SqlText(b"12abc"), value.SqlText(b"abc"), value.SqlText(b"1.0"),
  value.SqlText(b"1e3"), value.SqlText(b"1e400"), value.SqlText(b"-1e400"), value.SqlText(b"0x10"),
  value.SqlText(b"9223372036854775807"), value.SqlText(b"9223372036854775808"),
  value.SqlText(b"-9223372036854775808"), value.SqlText(b"48.00"), value.SqlText(b"1e-5"),
  value.SqlText(b"0.0"), value.SqlText(b"-0"), value.SqlText(b"00012"), value.SqlText(b"  -7.5  "),
  value.SqlText(bytes.from_ints([49, 50, 0, 51])?), value.SqlText(bytes.from_ints([49, 255, 50])?),
  value.SqlText(bytes.from_ints([255, 254])?), value.SqlText(b"3.0e+2"),
  value.SqlText(b"9223372036854775807.0"), value.SqlText(b"   "), value.SqlText(b"+"),
  value.SqlText(b"-"), value.SqlText(b".5"), value.SqlText(b"1e+"),
  value.SqlBlob(b""), value.SqlBlob(b"12"), value.SqlBlob(b"1.5"),
  value.SqlBlob(bytes.from_ints([49, 50, 0, 51])?), value.SqlBlob(bytes.from_ints([255, 254])?),
  value.SqlBlob(b"abc"), value.SqlBlob(b"0"), value.SqlBlob(b"1234"),
]

print f"boundary_values={boundary.len()}"
print "reference_note: text and blob values use hex literals and typeof/lower(hex()) wrappers because the module cannot bind or return invalid UTF-8 text; infinities use 1e400 literals and text wrappers; NaN inputs map to NULL; integers and finite reals bind as parameters"
var total_cases = 0
var total_mismatches = 0

var unary_cases: List[Case] = []
let cast_types = ["INTEGER", "REAL", "TEXT", "BLOB", "NUMERIC", "INT", "FLOA", "ANY"]
for input in boundary {
  unary_cases += [unary_case("-", input, arithmetic.negate(input))]
  unary_cases += [unary_case("+", input, arithmetic.plus(input))]
  unary_cases += [unary_case("~", input, arithmetic.bit_not(input))]
  unary_cases += [truth_case(input, false)]
  unary_cases += [truth_case(input, true)]
  for declared in cast_types {
    unary_cases += [cast_case(declared, input)]
  }
}
let unary_counts = run_cases("unary_cast_truth", unary_cases, 8)?
print f"{unary_counts.name}: cases={unary_counts.cases} mismatches={unary_counts.mismatches}"
total_cases += unary_counts.cases
total_mismatches += unary_counts.mismatches

var op_index = 0
while op_index < 5 {
  var cases: List[Case] = []
  for left in boundary {
    for right in boundary {
      cases += [arithmetic_case(op_index, left, right)]
    }
  }
  let counts = run_cases(f"arithmetic_{op_index}", cases, 8)?
  print f"{counts.name}: cases={counts.cases} mismatches={counts.mismatches}"
  total_cases += counts.cases
  total_mismatches += counts.mismatches
  op_index += 1
}

op_index = 0
while op_index < 4 {
  var cases: List[Case] = []
  for left in boundary {
    for right in boundary {
      cases += [bit_case(op_index, left, right)]
    }
  }
  let counts = run_cases(f"bitwise_{op_index}", cases, 8)?
  print f"{counts.name}: cases={counts.cases} mismatches={counts.mismatches}"
  total_cases += counts.cases
  total_mismatches += counts.mismatches
  op_index += 1
}

var concat_cases: List[Case] = []
for left in boundary {
  for right in boundary {
    concat_cases += [binary_case("||", left, right, arithmetic.concat(left, right))]
  }
}
let concat_counts = run_cases("concat", concat_cases, 8)?
print f"{concat_counts.name}: cases={concat_counts.cases} mismatches={concat_counts.mismatches}"
total_cases += concat_counts.cases
total_mismatches += concat_counts.mismatches

op_index = 0
while op_index < 2 {
  var cases: List[Case] = []
  for left in boundary {
    for right in boundary {
      cases += [logical_case(op_index, left, right)]
    }
  }
  let counts = run_cases(f"logical_{op_index}", cases, 8)?
  print f"{counts.name}: cases={counts.cases} mismatches={counts.mismatches}"
  total_cases += counts.cases
  total_mismatches += counts.mismatches
  op_index += 1
}

op_index = 0
while op_index < 6 {
  var cases: List[Case] = []
  for left in boundary {
    for right in boundary {
      cases += [comparison_case(op_index, "", value.Binary, left, right)]
    }
  }
  let counts = run_cases(f"compare_binary_{op_index}", cases, 8)?
  print f"{counts.name}: cases={counts.cases} mismatches={counts.mismatches}"
  total_cases += counts.cases
  total_mismatches += counts.mismatches
  op_index += 1
}

var is_cases: List[Case] = []
for left in boundary {
  for right in boundary {
    is_cases += [is_case(false, "", value.Binary, left, right)]
    is_cases += [is_case(true, "", value.Binary, left, right)]
  }
}
let is_counts = run_cases("is_equality", is_cases, 8)?
print f"{is_counts.name}: cases={is_counts.cases} mismatches={is_counts.mismatches}"
total_cases += is_counts.cases
total_mismatches += is_counts.mismatches

var text_boundary: List[value.Value] = []
for item in boundary {
  match item {
    value.SqlText(_) => text_boundary += [item]
    else => ()
  }
}
let collations: List[CollationSpec] = [
  CollationSpec(name: "BINARY", kind: value.Binary),
  CollationSpec(name: "NOCASE", kind: value.NoCase),
  CollationSpec(name: "RTRIM", kind: value.RTrim),
]
for spec in collations {
  op_index = 0
  while op_index < 6 {
    var cases: List[Case] = []
    for left in text_boundary {
      for right in text_boundary {
        cases += [comparison_case(op_index, spec.name, spec.kind, left, right)]
      }
    }
    let counts = run_cases(f"collate_{spec.name}_{op_index}", cases, 6)?
    print f"{counts.name}: cases={counts.cases} mismatches={counts.mismatches}"
    total_cases += counts.cases
    total_mismatches += counts.mismatches
    op_index += 1
  }
}

var random_cases: List[Case] = []
var seed = 20261224
var pair_index = 0
while pair_index < 20000 {
  let first = draw_random(seed)
  seed = first.state
  let second = draw_random(seed)
  seed = second.state
  let selector = pair_index % 25
  var item = arithmetic_case(0, first.value, second.value)
  if selector < 5 {
    item = arithmetic_case(selector, first.value, second.value)
  } else if selector < 9 {
    item = bit_case(selector - 5, first.value, second.value)
  } else if selector == 9 {
    item = binary_case("||", first.value, second.value, arithmetic.concat(first.value, second.value))
  } else if selector < 16 {
    item = comparison_case(selector - 10, "", value.Binary, first.value, second.value)
  } else if selector == 16 {
    item = is_case(false, "", value.Binary, first.value, second.value)
  } else if selector == 17 {
    item = is_case(true, "", value.Binary, first.value, second.value)
  } else if selector == 18 {
    item = logical_case(0, first.value, second.value)
  } else if selector == 19 {
    item = logical_case(1, first.value, second.value)
  } else if selector == 20 {
    let op = (pair_index / 25) % 6
    item = comparison_case(op, "NOCASE", value.NoCase, first.value, second.value)
  } else if selector == 21 {
    let op = (pair_index / 25) % 6
    item = comparison_case(op, "RTRIM", value.RTrim, first.value, second.value)
  } else if selector == 22 {
    let declared_index = (pair_index / 25) % 8
    item = cast_case(cast_types[declared_index], first.value)
  } else if selector == 23 {
    item = unary_case("-", first.value, arithmetic.negate(first.value))
  } else {
    item = truth_case(first.value, true)
  }
  random_cases += [item]
  pair_index += 1
}
let random_counts = run_cases("random_pairs", random_cases, 10)?
print f"{random_counts.name}: cases={random_counts.cases} mismatches={random_counts.mismatches}"
total_cases += random_counts.cases
total_mismatches += random_counts.mismatches

let storage_counts = run_storage_affinity(boundary, 8)?
print f"{storage_counts.name}: cases={storage_counts.cases} mismatches={storage_counts.mismatches}"
total_cases += storage_counts.cases
total_mismatches += storage_counts.mismatches

let strict_counts = run_strict_checks(boundary, 8)?
print f"{strict_counts.name}: cases={strict_counts.cases} mismatches={strict_counts.mismatches}"
total_cases += strict_counts.cases
total_mismatches += strict_counts.mismatches

let probes: List[value.Value] = [
  value.SqlNull, value.SqlInt(0), value.SqlReal(1.5), value.SqlReal(positive_infinity),
  value.SqlText(b"1"), value.SqlText(bytes.from_ints([49, 50, 0, 51])?), value.SqlBlob(b"12"),
]
let affinity_counts = run_comparison_affinity(boundary, probes, 8)?
print f"{affinity_counts.name}: cases={affinity_counts.cases} mismatches={affinity_counts.mismatches}"
total_cases += affinity_counts.cases
total_mismatches += affinity_counts.mismatches

let negative_case = Case(expr: "1", params: [], expected: value.SqlInt(2))
let negative_counts = run_cases("negative_control", [negative_case], 2)?
print f"negative_control: cases={negative_counts.cases} mismatches={negative_counts.mismatches}"
if negative_counts.mismatches != 1 {
  print "NEGATIVE CONTROL FAILED"
  exit 1
}

print f"boundary_values={boundary.len()} random_pairs=20000 total_cases={total_cases} total_mismatches={total_mismatches}"
if total_mismatches > 0 {
  print "DIFFERENTIAL FAILED"
  exit 1
}
print "DIFFERENTIAL PASSED"
exit 0
}
