##! Reference comparison of the native compound operators with SQLite 3.54.1 over synthetic and seeded random row streams.

use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.rel.operators.compound
use sqlite

type SqlCell = Union[Int, Float, Str, Bytes]?
type Tally = {comparisons: Int, mismatches: Int, reported: Int}
type DrawInt = {value: Int, state: Int}

pure limits(sort_rows: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: sort_rows)
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state_in: Int, bound: Int) -> DrawInt {
  let state = next_random(state_in)
  DrawInt(value: state % bound, state: state)
}

stream rows_of(input: List[List[value.Value]]) -> Stream[List[value.Value]] {
  for row in input {
    yield row
  }
}

pure text(value_text: Str) -> value.Value {
  value.SqlText(bytes.from_text(value_text))
}

pure text_bytes(ints: List[Int]) -> value.Value {
  value.SqlText(bytes.from_ints(ints) ?? b"")
}

pure blob(ints: List[Int]) -> value.Value {
  value.SqlBlob(bytes.from_ints(ints) ?? b"")
}

pure sql_literal(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL"
    value.SqlInt(integer) => f"{integer}"
    value.SqlReal(real_value) => {
      let text_value = f"{real_value}"
      let has_dot = text_value.find(".") != null
      let has_exponent = text_value.find("e") != null or text_value.find("E") != null
      if has_dot or has_exponent { text_value } else { text_value + ".0" }
    }
    value.SqlText(data) => f"(+CAST(X'{data.hex()}' AS TEXT))"
    value.SqlBlob(data) => f"X'{data.hex()}'"
  }
}

pure build_insert(table: Str, rows: List[List[value.Value]]) -> Str {
  let width = rows[0].len()
  var columns: List[Str] = ["id"]
  var column = 0
  while column < width {
    columns += [f"c{column}"]
    column += 1
  }
  var clauses: List[Str] = []
  var index = 0
  for row in rows {
    var parts: List[Str] = [f"{index}"]
    for item in row {
      parts += [sql_literal(item)]
    }
    clauses += ["(" + parts.join(", ") + ")"]
    index += 1
  }
  let column_list = columns.join(", ")
  f"INSERT INTO {table} ({column_list}) VALUES " + clauses.join(", ")
}

pure encode_column(column: Int) -> Str {
  let name = f"c{column}"
  f"typeof({name}), CASE typeof({name}) WHEN 'integer' THEN {name} WHEN 'real' THEN {name} ELSE NULL END, CASE typeof({name}) WHEN 'text' THEN lower(hex(CAST({name} AS BLOB))) WHEN 'blob' THEN lower(hex({name})) ELSE '' END"
}

pure encode_columns(ncols: Int) -> Str {
  var parts: List[Str] = []
  var column = 0
  while column < ncols {
    parts += [encode_column(column)]
    column += 1
  }
  parts.join(", ")
}

pure union_all_query(width: Int) -> Str {
  var columns: List[Str] = []
  var column = 0
  while column < width {
    columns += [f"c{column}"]
    column += 1
  }
  let column_list = columns.join(", ")
  f"SELECT {encode_columns(width)} FROM (SELECT {column_list} FROM l UNION ALL SELECT {column_list} FROM r)"
}

pure hex_digit(code: Int) -> Int {
  if code >= 48 and code <= 57 { return code - 48 }
  if code >= 97 and code <= 102 { return code - 87 }
  if code >= 65 and code <= 70 { return code - 55 }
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

pure decode_cell(type_cell: SqlCell, value_cell: SqlCell, hex_cell: SqlCell) -> value.Value {
  let kind = cell_string(type_cell)
  if kind == "null" { return value.SqlNull }
  if kind == "integer" {
    let dynamic: Any = value_cell
    if dynamic is Int { return value.SqlInt(dynamic) }
    return value.SqlNull
  }
  if kind == "real" {
    let dynamic: Any = value_cell
    if dynamic is Float { return value.SqlReal(dynamic) }
    return value.SqlNull
  }
  let data = decode_hex(cell_string(hex_cell))
  if kind == "text" { return value.SqlText(data) }
  if kind == "blob" { return value.SqlBlob(data) }
  value.SqlNull
}

pure decode_rows(query_rows: List[List[SqlCell]], ncols: Int) -> List[List[value.Value]] {
  var rows: List[List[value.Value]] = []
  for row in query_rows {
    var out_row: List[value.Value] = []
    var column = 0
    while column < ncols {
      let type_cell = row[column * 3]
      let value_cell = row[column * 3 + 1]
      let hex_cell = row[column * 3 + 2]
      out_row += [decode_cell(type_cell, value_cell, hex_cell)]
      column += 1
    }
    rows += [out_row]
  }
  rows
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

proc compare_rows(label: Str, native_rows: List[List[value.Value]], oracle_rows: List[List[value.Value]], tally_in: Tally) -> Tally {
  var tally = tally_in
  tally.comparisons += 1
  if native_rows.len() != oracle_rows.len() {
    tally.mismatches += 1
    if tally.reported < 8 {
      print f"MISMATCH {label}: row counts native={native_rows.len()} sqlite={oracle_rows.len()}"
      tally.reported += 1
    }
    return tally
  }
  var row_index = 0
  while row_index < oracle_rows.len() {
    let native_row = native_rows[row_index]
    let oracle_row = oracle_rows[row_index]
    tally.comparisons += 1
    if native_row.len() != oracle_row.len() {
      tally.mismatches += 1
      if tally.reported < 8 {
        print f"MISMATCH {label}: row {row_index} widths native={native_row.len()} sqlite={oracle_row.len()}"
        tally.reported += 1
      }
    } else {
      var column = 0
      while column < oracle_row.len() {
        tally.comparisons += 1
        if !same_value(native_row[column], oracle_row[column]) {
          tally.mismatches += 1
          if tally.reported < 8 {
            print f"MISMATCH {label}: row {row_index} column {column} native={show_value(native_row[column])} sqlite={show_value(oracle_row[column])}"
            tally.reported += 1
          }
        }
        column += 1
      }
    }
    row_index += 1
  }
  tally
}

proc fail_step() -> Result[Unit, failure.DbError] {
  Err(failure.DbError.Mismatch(message: "stream failure"))
}

stream failing_left() -> Stream[List[value.Value]] {
  yield [value.SqlInt(1)]
  let _ = fail_step()?
}

stream failing_right() -> Stream[List[value.Value]] {
  let _ = fail_step()?
  yield [value.SqlInt(9)]
}

proc collect_stream(rows: Stream[List[value.Value]]) -> Result[List[List[value.Value]]] {
  var out: List[List[value.Value]] = []
  for row in rows {
    out += [row]
  }
  Ok(out)
}

proc take_first_row(rows: Stream[List[value.Value]]) -> Result[List[List[value.Value]]] {
  var out: List[List[value.Value]] = []
  for row in rows {
    out += [row]
    break
  }
  Ok(out)
}

proc collect_union_all(left: List[List[value.Value]], right: List[List[value.Value]], collations: List[value.Collation]) -> Result[List[List[value.Value]]] {
  collect_stream(compound.union_all(rows_of(left), rows_of(right), collations))
}

proc expect_resource_limit(label: Str, outcome: Result[List[List[value.Value]]], expected: Str, tally_in: Tally) -> Tally {
  var tally = tally_in
  tally.comparisons += 1
  match outcome {
    Ok(_) => {
      tally.mismatches += 1
      if tally.reported < 8 {
        print f"MISMATCH {label}: expected ResourceLimit({expected}) but succeeded"
        tally.reported += 1
      }
    }
    Err(failure.DbError.ResourceLimit {limit, ..}) => {
      tally.comparisons += 1
      if limit != expected {
        tally.mismatches += 1
        if tally.reported < 8 {
          print f"MISMATCH {label}: ResourceLimit limit={limit} expected={expected}"
          tally.reported += 1
        }
      }
    }
    Err(_) => {
      tally.mismatches += 1
      if tally.reported < 8 {
        print f"MISMATCH {label}: expected ResourceLimit({expected}) but failed differently"
        tally.reported += 1
      }
    }
  }
  tally
}

proc expect_rows(label: Str, outcome: Result[List[List[value.Value]]], expected: List[List[value.Value]], tally_in: Tally) -> Tally {
  var tally = tally_in
  match outcome {
    Ok(native) => compare_rows(label, native, expected, tally)
    Err(_) => {
      tally.comparisons += 1
      tally.mismatches += 1
      if tally.reported < 8 {
        print f"MISMATCH {label}: expected rows but failed"
        tally.reported += 1
      }
      tally
    }
  }
}

proc expect_mismatch(label: Str, outcome: Result[List[List[value.Value]]], tally_in: Tally) -> Tally {
  var tally = tally_in
  tally.comparisons += 1
  match outcome {
    Ok(_) => {
      tally.mismatches += 1
      if tally.reported < 8 {
        print f"MISMATCH {label}: expected Mismatch but succeeded"
        tally.reported += 1
      }
    }
    Err(failure.DbError.Mismatch {..}) => {
      tally.comparisons += 1
    }
    Err(_) => {
      tally.mismatches += 1
      if tally.reported < 8 {
        print f"MISMATCH {label}: expected Mismatch but failed differently"
        tally.reported += 1
      }
    }
  }
  tally
}

proc run_union_all_case(label: Str, db, width: Int, left_rows: List[List[value.Value]], right_rows: List[List[value.Value]], collations: List[value.Collation], tally_in: Tally) -> Result[Tally] {
  let _ = db.execute("DELETE FROM l", [])?
  let _ = db.execute("DELETE FROM r", [])?
  if left_rows.len() > 0 {
    let _ = db.execute(build_insert("l", left_rows), [])?
  }
  if right_rows.len() > 0 {
    let _ = db.execute(build_insert("r", right_rows), [])?
  }
  let q = db.query(union_all_query(width), [])?
  let oracle = decode_rows(q.rows, width)
  let native = collect_union_all(left_rows, right_rows, collations)?
  Ok(compare_rows(label, native, oracle, tally_in))
}

proc main() {
  let db = sqlite.memory()?
  let version_query = db.query("SELECT sqlite_version()", [])?
  var sqlite_version = ""
  for row in version_query.rows {
    sqlite_version = cell_string(row[0])
  }
  print f"sqlite_version={sqlite_version}"
  assert sqlite_version == "3.54.1", "SQLite 3.54.1 is the compound oracle"
  let _ = db.execute("CREATE TABLE l(id INTEGER PRIMARY KEY, c0, c1, c2, c3)", [])?
  let _ = db.execute("CREATE TABLE r(id INTEGER PRIMARY KEY, c0, c1, c2, c3)", [])?

  var tally = Tally(comparisons: 0, mismatches: 0, reported: 0)
  var fixed_cases = 0
  var random_cases = 0

  let fixed_left: List[List[List[value.Value]]] = [
    [[value.SqlInt(1)], [value.SqlReal(1.0)], [value.SqlNull]],
    [[text("a")], [text("A")], [text("a ")]],
    [[value.SqlBlob(bytes.from_text("a"))], [text("a")]],
    [[value.SqlInt(1), text("x")], [value.SqlReal(1.0), text("X")]],
    [],
  ]
  let fixed_right: List[List[List[value.Value]]] = [
    [[value.SqlReal(1.0)], [value.SqlInt(2)]],
    [[text("A")], [text("b ")]],
    [[text("a")]],
    [[value.SqlInt(1), text("x")]],
    [],
  ]
  var fixed_index = 0
  while fixed_index < fixed_left.len() {
    let left_rows = fixed_left[fixed_index]
    let right_rows = fixed_right[fixed_index]
    let width = if left_rows.len() > 0 {
      left_rows[0].len()
    } else if right_rows.len() > 0 {
      right_rows[0].len()
    } else {
      1
    }
    var collations: List[value.Collation] = []
    var column = 0
    while column < width {
      collations += [value.Binary]
      column += 1
    }
    tally = run_union_all_case(f"fixed_union_all_{fixed_index}", db, width, left_rows, right_rows, collations, tally)?
    fixed_cases += 1
    fixed_index += 1
  }

  let pool: List[value.Value] = [
    value.SqlNull,
    value.SqlInt(-2), value.SqlInt(-1), value.SqlInt(0), value.SqlInt(1), value.SqlInt(2),
    value.SqlReal(-2.0), value.SqlReal(-0.0), value.SqlReal(0.0), value.SqlReal(1.0), value.SqlReal(2.0), value.SqlReal(1.5),
    text("a"), text("A"), text("a "), text("a  "), text("b"), text("B "), text(""),
    text_bytes([97, 0, 98]), text_bytes([255, 65]),
    value.SqlBlob(b""), value.SqlBlob(bytes.from_text("a")), value.SqlBlob(bytes.from_text("A")),
    value.SqlBlob(bytes.from_ints([97, 0]) ?? b""), value.SqlBlob(bytes.from_ints([255]) ?? b""),
  ]

  var seed = 20261225
  var case_index = 0
  while case_index < 120 {
    let width_draw = draw_below(seed, 3)
    seed = width_draw.state
    let width = width_draw.value + 1
    let left_count_draw = draw_below(seed, 10)
    seed = left_count_draw.state
    let left_count = left_count_draw.value
    let right_count_draw = draw_below(seed, 10)
    seed = right_count_draw.state
    let right_count = right_count_draw.value

    var left_rows: List[List[value.Value]] = []
    var row_index = 0
    while row_index < left_count {
      var row: List[value.Value] = []
      var column = 0
      while column < width {
        let pick = draw_below(seed, pool.len())
        seed = pick.state
        row += [pool[pick.value]]
        column += 1
      }
      left_rows += [row]
      row_index += 1
    }
    var right_rows: List[List[value.Value]] = []
    row_index = 0
    while row_index < right_count {
      var row: List[value.Value] = []
      var column = 0
      while column < width {
        if left_rows.len() > 0 and row_index == 0 and case_index % 2 == 0 {
          let source_row = left_rows[0]
          row += [source_row[column]]
        } else {
          let pick = draw_below(seed, pool.len())
          seed = pick.state
          row += [pool[pick.value]]
        }
        column += 1
      }
      right_rows += [row]
      row_index += 1
    }
    var collations: List[value.Collation] = []
    var column = 0
    while column < width {
      let collation_draw = draw_below(seed, 3)
      seed = collation_draw.state
      if collation_draw.value == 0 {
        collations += [value.Binary]
      } else if collation_draw.value == 1 {
        collations += [value.NoCase]
      } else {
        collations += [value.RTrim]
      }
      column += 1
    }
    tally = run_union_all_case(f"random_union_all_{case_index}", db, width, left_rows, right_rows, collations, tally)?
    random_cases += 1
    case_index += 1
  }

  let one_collation: List[value.Collation] = [value.Binary]
  tally = expect_rows("streaming_first_row_left", take_first_row(compound.union_all(failing_left(), rows_of([[value.SqlInt(9)]]), one_collation)), [[value.SqlInt(1)]], tally)
  tally = expect_rows("streaming_first_row_before_right", take_first_row(compound.union_all(rows_of([[value.SqlInt(1)]]), failing_right(), one_collation)), [[value.SqlInt(1)]], tally)
  tally = expect_mismatch("streaming_left_error_propagates", collect_stream(compound.union_all(failing_left(), rows_of([]), one_collation)), tally)
  tally = expect_mismatch("streaming_right_error_propagates", collect_stream(compound.union_all(rows_of([]), failing_right(), one_collation)), tally)

  let bad_left: List[List[value.Value]] = [[value.SqlInt(1), value.SqlInt(2)], [value.SqlInt(3)]]
  let good_right: List[List[value.Value]] = [[value.SqlInt(4)]]
  tally = expect_mismatch("mismatch_union_all_left_wide", collect_union_all(bad_left, [], [value.Binary]), tally)
  tally = expect_mismatch("mismatch_union_all_left_width", collect_union_all(bad_left, good_right, [value.Binary]), tally)
  tally = expect_mismatch("mismatch_union_all_right_width", collect_union_all([], bad_left, [value.Binary]), tally)
  tally = expect_mismatch("mismatch_union_all_zero_collations", collect_union_all([[value.SqlInt(1)]], [], []), tally)

  let negative_native = collect_union_all([[value.SqlInt(1)], [value.SqlInt(2)]], [], [value.Binary])?
  let wrong_oracle: List[List[value.Value]] = [[value.SqlInt(2)], [value.SqlInt(1)]]
  let negative_tally = compare_rows("negative_control", negative_native, wrong_oracle, Tally(comparisons: 0, mismatches: 0, reported: 0))
  print f"negative_control: comparisons={negative_tally.comparisons} mismatches={negative_tally.mismatches}"
  if negative_tally.mismatches == 0 {
    print "NEGATIVE CONTROL FAILED"
    exit 1
  }

  print f"fixed_cases={fixed_cases} random_cases={random_cases}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches}"
  db.close()?
  if tally.comparisons == 0 {
    print "COMPOUND REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "COMPOUND REFERENCE FAILED"
    exit 1
  }
  print "COMPOUND REFERENCE PASSED"
  exit 0
}
