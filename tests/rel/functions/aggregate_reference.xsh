use src.contracts.failure
use src.contracts.relation
use src.contracts.value
use src.rel.functions.aggregate
use src.rel.value.number
use sqlite

type DbCell = Union[Int, Float, Str, Bytes]?
type Sample = {label: Str, rows: List[List[value.Value]], collation: value.Collation}
type Variant = {name: Str, arity: Int, uses_collation: Bool}
type NativeResult = {ok: Bool, value: value.Value, message: Str}
type OracleResult = {ok: Bool, key: Str, message: Str}
type Counts = {name: Str, comparisons: Int, mismatches: Int}
type Draw = {value: Int, state: Int}
type RandomValue = {state: Int, value: value.Value}

const MAX_INT = 9223372036854775807
const MIN_INT = -9223372036854775807 - 1

pure text(content: Str) -> value.Value {
  value.SqlText(bytes.from_text(content))
}

pure text_bytes(codes: List[Int]) -> value.Value {
  value.SqlText(bytes.from_ints(codes) ?? b"")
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

pure blob_hex(hex_text: Str) -> value.Value {
  value.SqlBlob(decode_hex(hex_text))
}

pure jsonb_node(kind: Int, payload: Bytes) -> Bytes {
  let size = payload.len()
  var header: List[Int] = []
  if size <= 11 {
    header = [size * 16 + kind]
  } else if size <= 255 {
    header = [192 + kind, size]
  } else if size <= 65535 {
    header = [208 + kind, size / 256, size % 256]
  } else {
    header = [224 + kind, 0, 0, size / 256, size % 256]
  }
  var all = header
  var index = 0
  while index < size {
    all += [payload.byte_at(index) ?? 0]
    index += 1
  }
  bytes.from_ints(all) ?? b""
}

pure jsonb_value(kind: Int, payload: Bytes) -> value.Value {
  value.SqlBlob(jsonb_node(kind, payload))
}

pure row(x: value.Value) -> List[value.Value] {
  [x, value.SqlNull]
}

pure pair(x: value.Value, y: value.Value) -> List[value.Value] {
  [x, y]
}

pure cell_string(cell: DbCell) -> Str {
  let dynamic: Any = cell
  if dynamic is Str { return dynamic }
  ""
}

pure bits_hex(value_in: Float) -> Str {
  let packed = bytes.pack_float(value_in, "binary64", "big")
  match packed {
    Ok(data) => data.hex()
    Err(_) => "unpackable"
  }
}

pure value_key(item: value.Value) -> Str {
  match item {
    value.SqlNull => "null"
    value.SqlInt(integer) => "integer:" + number.integer_text(integer).hex()
    value.SqlReal(real_value) => if number.real_is_nan(real_value) { "real:nan" } else { "real:" + bits_hex(real_value) }
    value.SqlText(data) => "text:" + data.hex()
    value.SqlBlob(data) => "blob:" + data.hex()
  }
}

pure error_message(error_value: failure.DbError) -> Str {
  match error_value {
    failure.DbError.Sql {message} => message
    failure.DbError.Mismatch {message} => f"Mismatch:{message}"
    failure.DbError.Unsupported {feature, message} => f"Unsupported:{feature}:{message}"
    else => "DbError"
  }
}

pure detail_of_sqlite_error(message: Str) -> Str {
  let parts = message.split(separator: "SQL logic error: ")
  if parts.len() > 1 { return parts[parts.len() - 1] }
  let fallback = message.split(separator: ": ")
  if fallback.len() == 0 { return message }
  fallback[fallback.len() - 1]
}

pure literal_sql(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL"
    value.SqlInt(integer) => if integer == MIN_INT { "(-9223372036854775807-1)" } else { f"{integer}" }
    value.SqlReal(real_value) => {
      if number.real_is_nan(real_value) { return "NULL" }
      if real_value > 1.7976931348623157e308 { return "9e999" }
      if real_value < -1.7976931348623157e308 { return "-9e999" }
      if bits_hex(real_value) == "8000000000000000" { return "(-0.0)" }
      match number.real_to_text(real_value) {
        value.SqlText(data) => match data.utf8() {
          Ok(rendered) => rendered
          Err(_) => "NULL"
        }
        else => "NULL"
      }
    }
    value.SqlText(data) => f"CAST(X'{data.hex()}' AS TEXT)"
    value.SqlBlob(data) => f"X'{data.hex()}'"
  }
}

pure rows_sql(current: Sample) -> Str {
  if current.rows.len() == 0 {
    return "(SELECT NULL AS x, NULL AS y WHERE 0)"
  }
  var parts: List[Str] = []
  var index = 0
  while index < current.rows.len() {
    let current_row = current.rows[index]
    parts += [f"SELECT {literal_sql(current_row[0])} AS x, {literal_sql(current_row[1])} AS y"]
    index += 1
  }
  "(" + parts.join(" UNION ALL ") + ")"
}

pure collation_name(collation: value.Collation) -> Str {
  match collation {
    value.Binary => "BINARY"
    value.NoCase => "NOCASE"
    value.RTrim => "RTRIM"
  }
}

pure aggregate_sql(current: Variant, collation: value.Collation) -> Str {
  if current.name == "count" and current.arity == 0 { return "count(*)" }
  if current.uses_collation {
    return f"{current.name}(x COLLATE {collation_name(collation)})"
  }
  if current.arity == 1 { return f"{current.name}(x)" }
  f"{current.name}(x, y)"
}

pure run_native(current: Variant, current_sample: Sample) -> NativeResult {
  let started = aggregate.start(current.name, current.arity)
  match started {
    Err(error_value) => NativeResult(ok: false, value: value.SqlNull, message: error_message(error_value)),
    Ok(found) => {
      if found == null {
        return NativeResult(ok: false, value: value.SqlNull, message: "unknown aggregate")
      }
      var state_value = found
      var failed = false
      var failure_message = ""
      var row_index = 0
      while row_index < current_sample.rows.len() and !failed {
        let current_row = current_sample.rows[row_index]
        var operands: List[relation.Operand] = []
        if current.arity >= 1 {
          let operand_collation: value.Collation? = if current.uses_collation { current_sample.collation } else { null }
          operands += [relation.Operand(value: current_row[0], affinity: value.NoAffinity, collation: operand_collation, explicit: false, json: false)]
        }
        if current.arity >= 2 {
          operands += [relation.Operand(value: current_row[1], affinity: value.NoAffinity, collation: null, explicit: false, json: false)]
        }
        match aggregate.step(state_value, operands) {
          Ok(next_value) => state_value = next_value,
          Err(error_value) => {
            failed = true
            failure_message = error_message(error_value)
          }
        }
        row_index += 1
      }
      if failed {
        return NativeResult(ok: false, value: value.SqlNull, message: failure_message)
      }
      match aggregate.finish(state_value) {
        Ok(result_value) => NativeResult(ok: true, value: result_value, message: ""),
        Err(error_value) => NativeResult(ok: false, value: value.SqlNull, message: error_message(error_value))
      }
    }
  }
}

proc oracle_run(db, current: Variant, current_sample: Sample) -> OracleResult {
  let aggregate_expression = aggregate_sql(current, current_sample.collation)
  let source_sql = rows_sql(current_sample)
  let encoded = "CASE typeof(r) WHEN 'integer' THEN lower(hex(CAST(r AS BLOB))) WHEN 'real' THEN printf('%!.17g', r) WHEN 'text' THEN lower(hex(CAST(r AS BLOB))) WHEN 'blob' THEN lower(hex(r)) ELSE '' END"
  let float_cell = "CASE typeof(r) WHEN 'real' THEN CASE WHEN r > -1e999 AND r < 1e999 THEN r ELSE NULL END ELSE NULL END"
  let sql = f"SELECT typeof(r), {encoded}, {float_cell} FROM (SELECT {aggregate_expression} AS r FROM {source_sql})"
  match db.query(sql, []) {
    Err(error_value) => OracleResult(ok: false, key: "", message: detail_of_sqlite_error(error_value.message)),
    Ok(output) => {
      if output.rows.len() != 1 {
        return OracleResult(ok: false, key: "", message: f"unexpected row count {output.rows.len()}")
      }
      let result_row = output.rows[0]
      let kind = cell_string(result_row[0])
      let rendered = cell_string(result_row[1])
      if kind == "null" { return OracleResult(ok: true, key: "null", message: "") }
      if kind == "integer" { return OracleResult(ok: true, key: "integer:" + rendered, message: "") }
      if kind == "text" { return OracleResult(ok: true, key: "text:" + rendered, message: "") }
      if kind == "blob" { return OracleResult(ok: true, key: "blob:" + rendered, message: "") }
      if kind == "real" {
        let dynamic: Any = result_row[2]
        if dynamic is Float {
          let packed = bytes.pack_float(dynamic, "binary64", "big") ?? b""
          return OracleResult(ok: true, key: "real:" + packed.hex(), message: "")
        }
        if rendered == "Inf" { return OracleResult(ok: true, key: "real:7ff0000000000000", message: "") }
        if rendered == "-Inf" { return OracleResult(ok: true, key: "real:fff0000000000000", message: "") }
        return OracleResult(ok: false, key: "", message: f"unexpected real {rendered}")
      }
      OracleResult(ok: false, key: "", message: f"unexpected type {kind}")
    }
  }
}

pure results_match(native: NativeResult, oracle: OracleResult) -> Bool {
  if native.ok != oracle.ok { return false }
  if native.ok { return value_key(native.value) == oracle.key }
  native.message == oracle.message
}

pure native_summary(native: NativeResult) -> Str {
  if !native.ok { return "error:" + native.message }
  "value:" + value_key(native.value)
}

pure oracle_summary(oracle: OracleResult) -> Str {
  if !oracle.ok { return "error:" + oracle.message }
  "value:" + oracle.key
}

proc run_samples(db, category: Str, samples: List[Sample], variants: List[Variant], report_limit: Int) -> Counts {
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  var sample_index = 0
  while sample_index < samples.len() {
    let current_sample = samples[sample_index]
    var variant_index = 0
    while variant_index < variants.len() {
      let current_variant = variants[variant_index]
      let native = run_native(current_variant, current_sample)
      let oracle = oracle_run(db, current_variant, current_sample)
      comparisons += 1
      if !results_match(native, oracle) {
        mismatches += 1
        if reported < report_limit {
          reported += 1
          print f"MISMATCH {category} {current_sample.label} {current_variant.name}/{current_variant.arity} native={native_summary(native)} sqlite={oracle_summary(oracle)}"
        }
      }
      variant_index += 1
    }
    sample_index += 1
  }
  Counts(name: category, comparisons: comparisons, mismatches: mismatches)
}

proc run_arity_case(db, label: Str, name: Str, arg_count: Int, sql_expression: Str, source_sql: Str) -> Counts {
  let started = aggregate.start(name, arg_count)
  var native_ok = false
  var native_message = ""
  match started {
    Ok(_) => native_ok = true
    Err(error_value) => native_message = error_message(error_value)
  }
  var oracle_ok = false
  var oracle_message = ""
  let sql = f"SELECT {sql_expression} FROM {source_sql}"
  match db.query(sql, []) {
    Ok(_) => oracle_ok = true
    Err(error_value) => oracle_message = detail_of_sqlite_error(error_value.message)
  }
  let matched = !native_ok and !oracle_ok and native_message == oracle_message
  if !matched {
    print f"MISMATCH arity {label}: native_error={native_message} native_ok={native_ok} sqlite_error={oracle_message} sqlite_ok={oracle_ok}"
  }
  Counts(name: label, comparisons: 1, mismatches: if matched { 0 } else { 1 })
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state: Int, bound: Int) -> Draw {
  let next_state = next_random(state)
  Draw(value: next_state % bound, state: next_state)
}

pure random_value(state: Int) -> RandomValue {
  let kind_draw = draw_below(state, 10)
  let kind = kind_draw.value
  var seed = kind_draw.state
  if kind == 0 { return RandomValue(state: seed, value: value.SqlNull) }
  if kind == 1 {
    let draw = draw_below(seed, 61)
    return RandomValue(state: draw.state, value: value.SqlInt(draw.value - 30))
  }
  if kind == 2 {
    let draw = draw_below(seed, 12)
    let choices: List[Int] = [0, 1, -1, MAX_INT, MIN_INT, 4503599627370496, -4503599627370496, 9007199254740993, 16384, -16383, MAX_INT - 1, 255]
    return RandomValue(state: draw.state, value: value.SqlInt(choices[draw.value]))
  }
  if kind == 3 {
    let draw = draw_below(seed, 18)
    let choices: List[Float] = [0.0, -0.0, 0.1, 0.2, 0.3, 1.0, -1.0, 1.5, 2.5, 123456789.0, 1e308, -1e308, 4.9e-324, 1e-5, 1e16, 1e17, 0.30000000000000004, 1.7976931348623157e308]
    return RandomValue(state: draw.state, value: value.SqlReal(choices[draw.value]))
  }
  if kind == 4 {
    let draw = draw_below(seed, 3)
    if draw.value == 0 { return RandomValue(state: draw.state, value: value.SqlReal(1.0 / 0.0)) }
    if draw.value == 1 { return RandomValue(state: draw.state, value: value.SqlReal(-1.0 / 0.0)) }
    return RandomValue(state: draw.state, value: value.SqlReal(0.0 / 0.0))
  }
  if kind == 5 {
    let draw = draw_below(seed, 24)
    let choices: List[Str] = ["", "a", "b", "A", "Z", "abc", "12", " 12 ", "12abc", "15abc", "  ", ".", "-", "12.0", "1e2", "9223372036854775807", "9223372036854775808", "-0.0", "{\"a\":2}", "[1,2]", "null", "it's", "a\"b\\c", "line\nnext"]
    return RandomValue(state: draw.state, value: text(choices[draw.value]))
  }
  if kind == 6 {
    let length_draw = draw_below(seed, 7)
    seed = length_draw.state
    let alphabet: List[Int] = [0, 9, 10, 13, 31, 32, 34, 39, 65, 92, 97, 127, 128, 255]
    var codes: List[Int] = []
    var index = 0
    while index < length_draw.value {
      let byte_draw = draw_below(seed, 14)
      seed = byte_draw.state
      codes += [alphabet[byte_draw.value]]
      index += 1
    }
    return RandomValue(state: seed, value: text_bytes(codes))
  }
  if kind == 7 {
    let draw = draw_below(seed, 17)
    let choices: List[Str] = ["00", "01", "02", "0b", "0c", "1331", "232d31", "35312e35", "1761", "4430783130", "262e35", "26352e", "2a6122", "4c17611331", "5c17612b1331", "7b00000000000000", "48615c6e62"]
    return RandomValue(state: draw.state, value: blob_hex(choices[draw.value]))
  }
  if kind == 8 {
    let draw = draw_below(seed, 10)
    let choices: List[Str] = ["", "3135", "4142", "ff", "7b7d", "13", "31", "5b", "8bffffffffffffffff", "2c1761"]
    return RandomValue(state: draw.state, value: blob_hex(choices[draw.value]))
  }
  if kind == 9 {
    let draw = draw_below(seed, 8)
    let choices: List[Str] = ["3135", "3132616263", "2d3132", "302e35", "00", "4100ff", "7b7d", "c412307866666666666666666666666666666666666666666666"]
    return RandomValue(state: draw.state, value: blob_hex(choices[draw.value]))
  }
  RandomValue(state: seed, value: value.SqlNull)
}

proc random_samples(count: Int, initial_state: Int) -> List[Sample] {
  var samples: List[Sample] = []
  var seed = initial_state
  var sample_index = 0
  while sample_index < count {
    let row_draw = draw_below(seed, 7)
    seed = row_draw.state
    var rows: List[List[value.Value]] = []
    var row_index = 0
    while row_index < row_draw.value {
      let x_draw = random_value(seed)
      seed = x_draw.state
      let y_draw = random_value(seed)
      seed = y_draw.state
      rows += [pair(x_draw.value, y_draw.value)]
      row_index += 1
    }
    let collation_draw = draw_below(seed, 3)
    seed = collation_draw.state
    let collation = if collation_draw.value == 0 { value.Binary } else if collation_draw.value == 1 { value.NoCase } else { value.RTrim }
    samples += [Sample(label: f"random_{sample_index}", rows: rows, collation: collation)]
    sample_index += 1
  }
  samples
}

proc main() {
  let db = sqlite.memory()?
  let version_rows = db.query("SELECT sqlite_version()", [])?
  var sqlite_version = ""
  for version_row in version_rows.rows {
    sqlite_version = cell_string(version_row[0])
  }
  print f"sqlite_version={sqlite_version}"
  if sqlite_version != "3.54.1" {
    print "AGGREGATE REFERENCE FAILED: SQLite 3.54.1 is the aggregate oracle"
    exit 1
  }

  let variants: List[Variant] = [
    Variant(name: "count", arity: 0, uses_collation: false),
    Variant(name: "count", arity: 1, uses_collation: false),
    Variant(name: "sum", arity: 1, uses_collation: false),
    Variant(name: "total", arity: 1, uses_collation: false),
    Variant(name: "avg", arity: 1, uses_collation: false),
    Variant(name: "min", arity: 1, uses_collation: true),
    Variant(name: "max", arity: 1, uses_collation: true),
    Variant(name: "group_concat", arity: 1, uses_collation: false),
    Variant(name: "group_concat", arity: 2, uses_collation: false),
    Variant(name: "string_agg", arity: 2, uses_collation: false),
    Variant(name: "json_group_array", arity: 1, uses_collation: false),
    Variant(name: "json_group_object", arity: 2, uses_collation: false),
  ]

  let pos_inf = 1.0 / 0.0
  let neg_inf = -1.0 / 0.0
  let nan_value = 0.0 / 0.0

  var fixed: List[Sample] = []
  fixed += [Sample(label: "empty", rows: [], collation: value.Binary)]
  fixed += [Sample(label: "single_null", rows: [row(value.SqlNull)], collation: value.Binary)]
  fixed += [Sample(label: "all_null", rows: [row(value.SqlNull), row(value.SqlNull)], collation: value.Binary)]
  fixed += [Sample(label: "single_int", rows: [row(value.SqlInt(5))], collation: value.Binary)]
  fixed += [Sample(label: "single_text", rows: [row(text("abc"))], collation: value.Binary)]
  fixed += [Sample(label: "single_empty_text", rows: [row(text(""))], collation: value.Binary)]
  fixed += [Sample(label: "single_real", rows: [row(value.SqlReal(1.5))], collation: value.Binary)]
  fixed += [Sample(label: "single_pos_zero", rows: [row(value.SqlReal(0.0))], collation: value.Binary)]
  fixed += [Sample(label: "single_neg_zero", rows: [row(value.SqlReal(-0.0))], collation: value.Binary)]
  fixed += [Sample(label: "single_inf", rows: [row(value.SqlReal(pos_inf))], collation: value.Binary)]
  fixed += [Sample(label: "single_neg_inf", rows: [row(value.SqlReal(neg_inf))], collation: value.Binary)]
  fixed += [Sample(label: "single_nan", rows: [row(value.SqlReal(nan_value))], collation: value.Binary)]
  fixed += [Sample(label: "mixed_storage", rows: [
    row(value.SqlInt(12)), row(value.SqlReal(1.5)), row(text("ab")), row(text_bytes([97, 0, 98])),
    row(value.SqlNull), row(text("")), row(text("z")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "numeric_coercion", rows: [
    row(text("12")), row(text(" 12 ")), row(text("12abc")), row(text("12.0")), row(text("1e2")),
    row(text("abc")), row(text("")), row(text(".")), row(text("9223372036854775807")),
    row(text("9223372036854775808")), row(text("-9223372036854775808")),
    row(blob_hex("3135")), row(blob_hex("3132616263")), row(blob_hex("2d3132")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "sum_overflow_basic", rows: [row(value.SqlInt(MAX_INT)), row(value.SqlInt(1))], collation: value.Binary)]
  fixed += [Sample(label: "sum_overflow_cleared_real", rows: [row(value.SqlInt(MAX_INT)), row(value.SqlInt(1)), row(value.SqlReal(0.5))], collation: value.Binary)]
  fixed += [Sample(label: "sum_overflow_cleared_text", rows: [row(value.SqlInt(MAX_INT)), row(value.SqlInt(1)), row(text("abc"))], collation: value.Binary)]
  fixed += [Sample(label: "sum_overflow_not_cleared", rows: [row(value.SqlInt(MAX_INT)), row(value.SqlInt(1)), row(value.SqlInt(2))], collation: value.Binary)]
  fixed += [Sample(label: "sum_overflow_text_int", rows: [row(value.SqlInt(MAX_INT)), row(value.SqlInt(1)), row(text("2"))], collation: value.Binary)]
  fixed += [Sample(label: "sum_max_max", rows: [row(value.SqlInt(MAX_INT)), row(value.SqlInt(MAX_INT))], collation: value.Binary)]
  fixed += [Sample(label: "sum_neg_overflow", rows: [row(value.SqlInt(MIN_INT)), row(value.SqlInt(-1))], collation: value.Binary)]
  fixed += [Sample(label: "sum_infs_cancel", rows: [row(value.SqlReal(pos_inf)), row(value.SqlReal(neg_inf))], collation: value.Binary)]
  fixed += [Sample(label: "sum_inf_plus_finite", rows: [row(value.SqlReal(pos_inf)), row(value.SqlReal(1.0))], collation: value.Binary)]
  fixed += [Sample(label: "sum_1e308_pair", rows: [row(value.SqlReal(1e308)), row(value.SqlReal(1e308))], collation: value.Binary)]
  fixed += [Sample(label: "kahan_cancel", rows: [row(value.SqlReal(1.0)), row(value.SqlReal(1e100)), row(value.SqlReal(1.0)), row(value.SqlReal(-1e100))], collation: value.Binary)]
  var tiny_repeats: List[List[value.Value]] = []
  var repeat_index = 0
  while repeat_index < 12 {
    tiny_repeats += [row(value.SqlReal(0.1))]
    repeat_index += 1
  }
  fixed += [Sample(label: "kahan_many_tenths", rows: tiny_repeats, collation: value.Binary)]
  fixed += [Sample(label: "kahan_big_real", rows: [
    row(value.SqlReal(1e16)), row(value.SqlReal(1.0)), row(value.SqlReal(-1e16)),
  ], collation: value.Binary)]
  fixed += [Sample(label: "kahan_2p52", rows: [
    row(value.SqlInt(4503599627370496)), row(value.SqlReal(0.25)), row(value.SqlReal(0.25)),
    row(value.SqlReal(0.25)), row(value.SqlReal(0.25)),
  ], collation: value.Binary)]
  fixed += [Sample(label: "sum_small_then_big", rows: [row(value.SqlReal(0.5)), row(value.SqlInt(MAX_INT))], collation: value.Binary)]
  fixed += [Sample(label: "sum_big_then_small", rows: [row(value.SqlInt(MAX_INT)), row(value.SqlReal(0.5))], collation: value.Binary)]
  fixed += [Sample(label: "sum_big_small_int", rows: [row(value.SqlInt(MAX_INT)), row(value.SqlReal(0.5)), row(value.SqlInt(2))], collation: value.Binary)]
  fixed += [Sample(label: "sum_split_int", rows: [row(value.SqlInt(16385)), row(value.SqlReal(0.5))], collation: value.Binary)]
  fixed += [Sample(label: "sum_split_neg_int", rows: [row(value.SqlInt(-16385)), row(value.SqlReal(0.5))], collation: value.Binary)]
  fixed += [Sample(label: "sum_large_exact", rows: [row(value.SqlInt(9007199254740993)), row(value.SqlInt(-9007199254740992))], collation: value.Binary)]
  fixed += [Sample(label: "gc_types", rows: [
    pair(value.SqlInt(12), text(",")), pair(value.SqlReal(1.5), text("-")), pair(blob_hex("6162"), text("|")),
    pair(blob_hex("610062"), text("")), pair(value.SqlNull, text("?")), pair(text(""), text("x")),
    pair(text("z"), blob_hex("2c00")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "gc_varying_separator", rows: [
    pair(text("a"), text("1")), pair(text("b"), text("2")), pair(text("c"), text("3")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "gc_separator_first_null", rows: [
    pair(text("a"), value.SqlNull), pair(text("b"), text("-")), pair(text("c"), value.SqlNull),
  ], collation: value.Binary)]
  fixed += [Sample(label: "gc_separator_null", rows: [pair(text("a"), value.SqlNull), pair(text("b"), value.SqlNull)], collation: value.Binary)]
  fixed += [Sample(label: "gc_real_format", rows: [
    row(value.SqlReal(1.0)), row(value.SqlReal(0.1)), row(value.SqlReal(1e308)),
    row(value.SqlReal(pos_inf)), row(value.SqlReal(neg_inf)), row(value.SqlReal(-0.0)),
    row(value.SqlReal(1e-5)), row(value.SqlReal(4.9e-324)),
  ], collation: value.Binary)]
  fixed += [Sample(label: "gc_blob_utf8", rows: [
    row(blob_hex("ff00fe")), row(blob_hex("41")), row(blob_hex("42")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "string_agg_basic", rows: [
    pair(text("a"), text("-")), pair(text("b"), text("-")), pair(value.SqlNull, text("-")),
    pair(text(""), text("-")), pair(text("c"), text("|")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "minmax_mixed", rows: [
    row(value.SqlInt(1)), row(value.SqlReal(1.0)), row(text("a")), row(text("A")),
    row(blob_hex("00")), row(blob_hex("ff")), row(value.SqlNull), row(value.SqlReal(0.5)),
    row(text("b")), row(value.SqlInt(2)),
  ], collation: value.Binary)]
  fixed += [Sample(label: "minmax_tie_real_int", rows: [row(value.SqlReal(1.0)), row(value.SqlInt(1))], collation: value.Binary)]
  fixed += [Sample(label: "minmax_tie_int_real", rows: [row(value.SqlInt(1)), row(value.SqlReal(1.0))], collation: value.Binary)]
  fixed += [Sample(label: "minmax_neg_zero", rows: [row(value.SqlReal(-0.0)), row(value.SqlReal(0.0))], collation: value.Binary)]
  fixed += [Sample(label: "minmax_pos_zero", rows: [row(value.SqlReal(0.0)), row(value.SqlReal(-0.0))], collation: value.Binary)]
  fixed += [Sample(label: "minmax_blobs", rows: [
    row(blob_hex("00")), row(blob_hex("0000")), row(blob_hex("ff")), row(blob_hex("")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "minmax_inf_nan", rows: [
    row(value.SqlReal(pos_inf)), row(value.SqlReal(neg_inf)), row(value.SqlReal(nan_value)),
    row(value.SqlReal(1e308)), row(value.SqlReal(-1e308)), row(value.SqlNull),
  ], collation: value.Binary)]
  fixed += [Sample(label: "minmax_nocase", rows: [
    row(text("a")), row(text("B")), row(text("C")), row(text("b")), row(value.SqlNull),
  ], collation: value.NoCase)]
  fixed += [Sample(label: "minmax_rtrim", rows: [
    row(text("a ")), row(text("a")), row(text("b")), row(text("a  ")),
  ], collation: value.RTrim)]
  fixed += [Sample(label: "minmax_binary_nul", rows: [
    row(text_bytes([97, 0, 98])), row(text_bytes([97, 0])), row(text("a")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "minmax_nocase_nul", rows: [
    row(text_bytes([97, 0, 98])), row(text_bytes([97, 0])), row(text("A")),
  ], collation: value.NoCase)]
  fixed += [Sample(label: "minmax_rtrim_nul", rows: [
    row(text_bytes([97, 32, 0])), row(text_bytes([97, 32])), row(text("a")),
  ], collation: value.RTrim)]
  fixed += [Sample(label: "json_array_types", rows: [
    row(value.SqlInt(1)), row(value.SqlReal(1.5)), row(text("a\"b\\c")), row(value.SqlNull),
    row(value.SqlReal(-0.0)), row(value.SqlReal(0.0)), row(value.SqlReal(pos_inf)),
    row(value.SqlReal(neg_inf)), row(value.SqlReal(nan_value)),
    row(value.SqlInt(MIN_INT)), row(value.SqlInt(MAX_INT)),
  ], collation: value.Binary)]
  var control_codes: List[Int] = []
  var control_byte = 0
  while control_byte < 32 {
    control_codes += [control_byte]
    control_byte += 1
  }
  control_codes += [34, 39, 92, 127, 128, 255]
  fixed += [Sample(label: "json_array_controls", rows: [row(text_bytes(control_codes))], collation: value.Binary)]
  fixed += [Sample(label: "json_plain_text", rows: [
    row(text("{\"a\":2}")), row(text("[1,2]")), row(text("null")), row(text("true")),
    row(text("1")), row(text("{\"a\":\"b\"}")),
  ], collation: value.Binary)]
  var valid_jsonb_hexes: List[Str] = ["00", "01", "02", "0b", "0c", "1331", "232d31", "35312e35", "1761", "4430783130", "262e35", "26352e", "2a6122", "4c17611331", "5c17612b1331", "7b00000000000000", "48615c6e62", "295c76"]
  var jsonb_rows: List[List[value.Value]] = []
  for hex_text in valid_jsonb_hexes {
    jsonb_rows += [row(blob_hex(hex_text))]
  }
  fixed += [Sample(label: "json_valid_jsonb", rows: jsonb_rows, collation: value.Binary)]
  let int5_large = bytes.from_text("0xffffffffffffffff")
  let int5_overflow = bytes.from_text("0x10000000000000000")
  let crafted_payload = bytes.concat([
    jsonb_node(3, bytes.from_text("1")),
    jsonb_node(10, bytes.from_ints([97, 34]) ?? b""),
    jsonb_node(0, b""),
  ])
  let crafted_object_payload = bytes.concat([
    jsonb_node(7, bytes.from_text("k")),
    jsonb_node(3, bytes.from_text("1")),
  ])
  let text5_payload = bytes.from_ints([97, 34, 10, 92, 39, 92, 118, 92, 120, 52, 49, 92, 48, 92, 10, 92, 113, 92, 13, 10, 92, 226, 128, 168]) ?? b""
  fixed += [Sample(label: "json_crafted_jsonb", rows: [
    row(jsonb_value(4, bytes.from_text("0x10"))),
    row(jsonb_value(4, int5_large)),
    row(jsonb_value(4, int5_overflow)),
    row(jsonb_value(4, bytes.from_text("-0x10"))),
    row(jsonb_value(5, bytes.from_text(".5"))),
    row(jsonb_value(5, bytes.from_text("5."))),
    row(jsonb_value(5, bytes.from_text("-.5"))),
    row(jsonb_value(6, bytes.from_text(".5"))),
    row(jsonb_value(6, bytes.from_text("5."))),
    row(jsonb_value(6, bytes.from_text("-.5"))),
    row(jsonb_value(7, bytes.from_text("a"))),
    row(jsonb_value(8, bytes.from_text("a\\nb"))),
    row(jsonb_value(9, text5_payload)),
    row(jsonb_value(10, bytes.from_ints([97, 34, 92, 10]) ?? b"")),
    row(jsonb_value(11, crafted_payload)),
    row(jsonb_value(12, crafted_object_payload)),
    row(jsonb_value(11, bytes.from_ints([0, 0, 0, 0, 0, 0, 0]) ?? b"")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "json_blob_rejected_empty", rows: [row(blob_hex(""))], collation: value.Binary)]
  fixed += [Sample(label: "json_blob_rejected_text", rows: [row(blob_hex("3135")), row(blob_hex("7b7d"))], collation: value.Binary)]
  fixed += [Sample(label: "json_blob_malformed_large", rows: [row(blob_hex("8bffffffffffffffff"))], collation: value.Binary)]
  fixed += [Sample(label: "json_blob_malformed_object", rows: [row(jsonb_value(12, jsonb_node(7, bytes.from_text("a"))))], collation: value.Binary)]
  fixed += [Sample(label: "json_blob_malformed_text5", rows: [row(jsonb_value(9, bytes.from_ints([92, 120]) ?? b""))], collation: value.Binary)]
  fixed += [Sample(label: "json_object_null_keys", rows: [
    pair(value.SqlNull, value.SqlInt(2)), pair(text("a"), value.SqlInt(1)),
    pair(value.SqlNull, blob_hex("ff")), pair(text("b"), value.SqlInt(3)),
    pair(value.SqlNull, value.SqlNull),
  ], collation: value.Binary)]
  fixed += [Sample(label: "json_object_duplicate_keys", rows: [
    pair(text("a"), value.SqlInt(1)), pair(text("a"), value.SqlInt(2)),
  ], collation: value.Binary)]
  fixed += [Sample(label: "json_object_empty_keys", rows: [
    pair(text(""), value.SqlInt(1)), pair(text_bytes([0, 65]), value.SqlInt(2)),
    pair(blob_hex("0041"), value.SqlInt(3)), pair(blob_hex(""), value.SqlInt(4)),
  ], collation: value.Binary)]
  fixed += [Sample(label: "json_object_numeric_keys", rows: [
    pair(value.SqlInt(12), value.SqlInt(1)), pair(value.SqlReal(1.5), value.SqlInt(2)),
    pair(value.SqlReal(pos_inf), value.SqlInt(3)), pair(value.SqlReal(neg_inf), value.SqlInt(4)),
    pair(value.SqlReal(-0.0), value.SqlInt(5)), pair(value.SqlReal(1e-5), value.SqlInt(6)),
    pair(value.SqlReal(1e308), value.SqlInt(7)),
  ], collation: value.Binary)]
  fixed += [Sample(label: "json_object_key_escaping", rows: [
    pair(text("a\"b\\c\n"), value.SqlInt(1)), pair(text_bytes([65, 0, 66]), value.SqlInt(2)),
    pair(blob_hex("41220043"), value.SqlInt(3)), pair(text("é😀"), value.SqlInt(4)),
    pair(text_bytes(control_codes), value.SqlInt(5)),
  ], collation: value.Binary)]
  fixed += [Sample(label: "json_object_json_text_value", rows: [
    pair(text("k"), text("{\"a\":2}")), pair(text("arr"), text("[1,2]")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "json_object_jsonb_value", rows: [
    pair(text("k"), blob_hex("4c17611331")), pair(text("arr"), blob_hex("0b")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "json_object_invalid_blob_value", rows: [
    pair(text("k"), blob_hex("ff")),
  ], collation: value.Binary)]
  fixed += [Sample(label: "json_object_blob_key_nul", rows: [
    pair(blob_hex("41220043"), value.SqlInt(1)),
  ], collation: value.Binary)]

  var totals = Counts(name: "total", comparisons: 0, mismatches: 0)
  let fixed_counts = run_samples(db, "fixed", fixed, variants, 16)
  print f"fixed: comparisons={fixed_counts.comparisons} mismatches={fixed_counts.mismatches}"
  totals.comparisons += fixed_counts.comparisons
  totals.mismatches += fixed_counts.mismatches

  let source_rows = "(SELECT 1 AS x, 2 AS y)"
  var arity_cases: List[Counts] = []
  arity_cases += [run_arity_case(db, "count_two", "count", 2, "count(x, y)", source_rows)]
  arity_cases += [run_arity_case(db, "sum_zero", "sum", 0, "sum()", source_rows)]
  arity_cases += [run_arity_case(db, "sum_two", "sum", 2, "sum(x, y)", source_rows)]
  arity_cases += [run_arity_case(db, "sum_upper", "SUM", 2, "SUM(x, y)", source_rows)]
  arity_cases += [run_arity_case(db, "total_two", "total", 2, "total(x, y)", source_rows)]
  arity_cases += [run_arity_case(db, "avg_two", "avg", 2, "avg(x, y)", source_rows)]
  arity_cases += [run_arity_case(db, "min_zero", "min", 0, "min()", source_rows)]
  arity_cases += [run_arity_case(db, "max_zero", "max", 0, "max()", source_rows)]
  arity_cases += [run_arity_case(db, "group_concat_zero", "group_concat", 0, "group_concat()", source_rows)]
  arity_cases += [run_arity_case(db, "group_concat_three", "group_concat", 3, "group_concat(x, y, 1)", source_rows)]
  arity_cases += [run_arity_case(db, "string_agg_one", "string_agg", 1, "string_agg(x)", source_rows)]
  arity_cases += [run_arity_case(db, "string_agg_three", "string_agg", 3, "string_agg(x, y, 1)", source_rows)]
  arity_cases += [run_arity_case(db, "json_group_array_zero", "json_group_array", 0, "json_group_array()", source_rows)]
  arity_cases += [run_arity_case(db, "json_group_array_two", "json_group_array", 2, "json_group_array(x, y)", source_rows)]
  arity_cases += [run_arity_case(db, "json_group_object_one", "json_group_object", 1, "json_group_object(x)", source_rows)]
  arity_cases += [run_arity_case(db, "json_group_object_three", "json_group_object", 3, "json_group_object(x, y, 1)", source_rows)]
  var arity_comparisons = 0
  var arity_mismatches = 0
  for case_counts in arity_cases {
    arity_comparisons += case_counts.comparisons
    arity_mismatches += case_counts.mismatches
  }
  print f"arity: comparisons={arity_comparisons} mismatches={arity_mismatches}"
  totals.comparisons += arity_comparisons
  totals.mismatches += arity_mismatches

  var interface_checks = 0
  var interface_failures = 0
  interface_checks += 1
  match aggregate.start("nosuchagg", 1) {
    Ok(found) => match found {
      null => ()
      else => {
        interface_failures += 1
        print "INTERFACE FAILED unknown name did not return null"
      }
    }
    Err(_) => {
      interface_failures += 1
      print "INTERFACE FAILED unknown name returned an error"
    }
  }
  interface_checks += 1
  match db.query("SELECT nosuchagg(x) FROM (SELECT 1 AS x)", []) {
    Err(error_value) => {
      let detail = detail_of_sqlite_error(error_value.message)
      if detail != "no such function: nosuchagg" {
        interface_failures += 1
        print f"INTERFACE FAILED unknown sqlite detail={detail}"
      }
    }
    Ok(_) => {
      interface_failures += 1
      print "INTERFACE FAILED sqlite accepted unknown aggregate"
    }
  }
  interface_checks += 1
  match aggregate.start("min", 2) {
    Ok(found) => match found {
      null => ()
      else => {
        interface_failures += 1
        print "INTERFACE FAILED scalar min arity did not return null"
      }
    }
    Err(_) => {
      interface_failures += 1
      print "INTERFACE FAILED scalar min arity returned an error"
    }
  }
  interface_checks += 1
  match aggregate.start("MAX", 2) {
    Ok(found) => match found {
      null => ()
      else => {
        interface_failures += 1
        print "INTERFACE FAILED scalar MAX arity did not return null"
      }
    }
    Err(_) => {
      interface_failures += 1
      print "INTERFACE FAILED scalar MAX arity returned an error"
    }
  }
  interface_checks += 1
  match aggregate.start("group_concat", 1) {
    Ok(found) => {
      if found == null {
        interface_failures += 1
        print "INTERFACE FAILED group_concat start returned null"
      } else {
        match aggregate.step(found, []) {
          Err(failure.DbError.Mismatch {message}) => {
            if message == "" {
              interface_failures += 1
              print "INTERFACE FAILED step mismatch message empty"
            }
          }
          else => {
            interface_failures += 1
            print "INTERFACE FAILED step accepted wrong operand count"
          }
        }
      }
    }
    Err(_) => {
      interface_failures += 1
      print "INTERFACE FAILED group_concat start returned error"
    }
  }
  print f"interface: checks={interface_checks} failures={interface_failures}"

  let random_cases = random_samples(3000, 1234567)
  let random_counts = run_samples(db, "random", random_cases, variants, 16)
  print f"random: groups={random_cases.len()} comparisons={random_counts.comparisons} mismatches={random_counts.mismatches}"
  totals.comparisons += random_counts.comparisons
  totals.mismatches += random_counts.mismatches

  let negative_sample = Sample(label: "negative_control", rows: [row(value.SqlInt(7))], collation: value.Binary)
  let negative_variant = Variant(name: "count", arity: 0, uses_collation: false)
  let negative_native = run_native(negative_variant, negative_sample)
  let wrong_result = NativeResult(ok: true, value: value.SqlInt(8), message: "")
  let wrong_oracle = OracleResult(ok: true, key: value_key(wrong_result.value), message: "")
  var negative_caught = 0
  if !results_match(negative_native, wrong_oracle) { negative_caught += 1 }
  print f"negative_control: caught={negative_caught}"
  if negative_caught != 1 {
    print "AGGREGATE REFERENCE FAILED: deliberately wrong expectation was not caught"
    exit 1
  }

  print f"total: comparisons={totals.comparisons} mismatches={totals.mismatches}"
  db.close()?
  if totals.comparisons == 0 {
    print "AGGREGATE REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if random_cases.len() < 3000 {
    print f"AGGREGATE REFERENCE FAILED: only {random_cases.len()} random groups"
    exit 1
  }
  if totals.mismatches > 0 {
    print "AGGREGATE REFERENCE FAILED"
    exit 1
  }
  if interface_failures > 0 {
    print "AGGREGATE REFERENCE FAILED: interface checks"
    exit 1
  }
  print "AGGREGATE REFERENCE PASSED"
  exit 0
}
