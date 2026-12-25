##! Reference comparison of the native sort, sort_limit and distinct operators with SQLite 3.54.1 over synthetic and seeded random rows.

use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use src.rel.operators.sort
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

pure collation_sql(collation: value.Collation) -> Str {
  match collation {
    value.Binary => "BINARY"
    value.NoCase => "NOCASE"
    value.RTrim => "RTRIM"
  }
}

pure direction_sql(direction: sort.Direction) -> Str {
  match direction {
    sort.Ascending => "ASC"
    sort.Descending => "DESC"
  }
}

pure key_sql(key: sort.SortKey, explicit_nulls: Bool) -> Str {
  var clause = f"c{key.column} COLLATE {collation_sql(key.collation)} {direction_sql(key.direction)}"
  if explicit_nulls {
    let nulls_clause = match key.nulls {
      sort.NullsFirst => " NULLS FIRST"
      sort.NullsLast => " NULLS LAST"
    }
    clause += nulls_clause
  }
  clause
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

pure row_sql(index: Int, row: List[value.Value]) -> Str {
  var parts: List[Str] = [f"{index}"]
  var column = 0
  while column < 4 {
    if column < row.len() {
      parts += [sql_literal(row[column])]
    } else {
      parts += ["NULL"]
    }
    column += 1
  }
  "(" + parts.join(", ") + ")"
}

pure build_insert(rows: List[List[value.Value]]) -> Str {
  var clauses: List[Str] = []
  var index = 0
  for row in rows {
    clauses += [row_sql(index, row)]
    index += 1
  }
  "INSERT INTO t VALUES " + clauses.join(", ")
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

pure sort_query(ncols: Int, keys: List[sort.SortKey], explicit_nulls: Bool, limit_value: Int, include_limit: Bool) -> Str {
  var clauses: List[Str] = []
  for key in keys {
    clauses += [key_sql(key, explicit_nulls)]
  }
  clauses += ["id ASC"]
  let order_by = clauses.join(", ")
  var query = f"SELECT {encode_columns(ncols)} FROM t ORDER BY {order_by}"
  if include_limit {
    query += f" LIMIT {limit_value}"
  }
  query
}

pure distinct_query(ncols: Int, collations: List[value.Collation]) -> Str {
  var groups: List[Str] = []
  var column = 0
  while column < ncols {
    groups += [f"c{column} COLLATE {collation_sql(collations[column])}"]
    column += 1
  }
  let group_by = groups.join(", ")
  let columns = encode_columns(ncols)
  f"SELECT {columns} FROM t WHERE id IN (SELECT min(id) FROM t GROUP BY {group_by}) ORDER BY id ASC"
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

proc collect_sort(rows: List[List[value.Value]], keys: List[sort.SortKey], bounds: transaction.Limits) -> Result[List[List[value.Value]]] {
  var out: List[List[value.Value]] = []
  for row in sort.sort(rows_of(rows), keys, bounds) {
    out += [row]
  }
  Ok(out)
}

proc collect_limit(rows: List[List[value.Value]], keys: List[sort.SortKey], limit_value: Int, bounds: transaction.Limits) -> Result[List[List[value.Value]]] {
  var out: List[List[value.Value]] = []
  for row in sort.sort_limit(rows_of(rows), keys, limit_value, bounds) {
    out += [row]
  }
  Ok(out)
}

proc collect_distinct(rows: List[List[value.Value]], collations: List[value.Collation], bounds: transaction.Limits) -> Result[List[List[value.Value]]] {
  var out: List[List[value.Value]] = []
  for row in sort.distinct(rows_of(rows), collations, bounds) {
    out += [row]
  }
  Ok(out)
}

proc run_plain_sort_case(label: Str, db, width: Int, rows: List[List[value.Value]], keys: List[sort.SortKey], explicit_nulls: Bool, tally_in: Tally) -> Result[Tally] {
  let _ = db.execute("DELETE FROM t", [])?
  if rows.len() > 0 {
    let _ = db.execute(build_insert(rows), [])?
  }
  let q = db.query(sort_query(width, keys, explicit_nulls, 0, false), [])?
  let oracle = decode_rows(q.rows, width)
  let native = collect_sort(rows, keys, limits(1000))?
  Ok(compare_rows(label, native, oracle, tally_in))
}

proc run_limit_case(label: Str, db, width: Int, rows: List[List[value.Value]], keys: List[sort.SortKey], explicit_nulls: Bool, limit_value: Int, tally_in: Tally) -> Result[Tally] {
  let _ = db.execute("DELETE FROM t", [])?
  if rows.len() > 0 {
    let _ = db.execute(build_insert(rows), [])?
  }
  let q = db.query(sort_query(width, keys, explicit_nulls, limit_value, true), [])?
  let oracle = decode_rows(q.rows, width)
  let native = collect_limit(rows, keys, limit_value, limits(1000))?
  Ok(compare_rows(label, native, oracle, tally_in))
}

proc run_distinct_case(label: Str, db, width: Int, rows: List[List[value.Value]], collations: List[value.Collation], tally_in: Tally) -> Result[Tally] {
  let _ = db.execute("DELETE FROM t", [])?
  if rows.len() > 0 {
    let _ = db.execute(build_insert(rows), [])?
  }
  let q = db.query(distinct_query(width, collations), [])?
  let oracle = decode_rows(q.rows, width)
  let native = collect_distinct(rows, collations, limits(1000))?
  Ok(compare_rows(label, native, oracle, tally_in))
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

proc main() {
  let db = sqlite.memory()?
  let version_query = db.query("SELECT sqlite_version()", [])?
  var sqlite_version = ""
  for row in version_query.rows {
    sqlite_version = cell_string(row[0])
  }
  print f"sqlite_version={sqlite_version}"
  assert sqlite_version == "3.54.1", "SQLite 3.54.1 is the ordering oracle"
  let _ = db.execute("CREATE TABLE t(id INTEGER, c0, c1, c2, c3)", [])?

  var tally = Tally(comparisons: 0, mismatches: 0, reported: 0)
  var fixed_cases = 0
  var default_cases = 0
  var limit_cases = 0
  var distinct_fixed_cases = 0
  var order_tables = 0
  var limit_tables = 0
  var distinct_tables = 0

  let mixed: List[List[value.Value]] = [
    [value.SqlInt(2), text("b"), value.SqlBlob(bytes.from_ints([122]) ?? b"")],
    [value.SqlInt(1), text("A"), value.SqlBlob(bytes.from_text("a"))],
    [value.SqlNull, text("a "), value.SqlBlob(b"")],
    [value.SqlReal(1.0), text("a"), value.SqlNull],
    [value.SqlReal(-0.0), text_bytes([97, 0, 98]), value.SqlInt(-5)],
    [value.SqlReal(0.0), text_bytes([255, 65]), text("0")],
    [value.SqlInt(0), text(""), value.SqlReal(2.5)],
    [text("1"), value.SqlInt(1), text("A")],
    [value.SqlBlob(bytes.from_ints([0]) ?? b""), value.SqlInt(-1), value.SqlReal(-2.0)],
    [value.SqlInt(-2), text("ab "), value.SqlBlob(bytes.from_text("a "))],
    [value.SqlReal(1.5), text("AB"), value.SqlInt(2)],
    [value.SqlNull, value.SqlInt(2), value.SqlBlob(bytes.from_ints([255]) ?? b"")],
  ]

  let collations: List[value.Collation] = [value.Binary, value.NoCase, value.RTrim]
  var column = 0
  while column < 3 {
    var collation_index = 0
    while collation_index < 3 {
      var direction_index = 0
      while direction_index < 2 {
        let direction = if direction_index == 0 { sort.Ascending } else { sort.Descending }
        var nulls_index = 0
        while nulls_index < 2 {
          let nulls = if nulls_index == 0 { sort.NullsFirst } else { sort.NullsLast }
          let keys: List[sort.SortKey] = [sort.SortKey(column: column, collation: collations[collation_index], direction: direction, nulls: nulls)]
          let label = f"fixed_col{column}_c{collation_index}_d{direction_index}_n{nulls_index}"
          tally = run_plain_sort_case(label, db, 3, mixed, keys, true, tally)?
          fixed_cases += 1
          nulls_index += 1
        }
        direction_index += 1
      }
      collation_index += 1
    }
    column += 1
  }

  var direction_index = 0
  while direction_index < 2 {
    let direction = if direction_index == 0 { sort.Ascending } else { sort.Descending }
    let default_keys: List[sort.SortKey] = [sort.SortKey(column: 1, collation: value.NoCase, direction: direction, nulls: sort.default_nulls(direction))]
    tally = run_plain_sort_case(f"default_nulls_d{direction_index}", db, 3, mixed, default_keys, false, tally)?
    default_cases += 1
    direction_index += 1
  }

  let multi_keys: List[sort.SortKey] = [
    sort.SortKey(column: 0, collation: value.Binary, direction: sort.Ascending, nulls: sort.NullsLast),
    sort.SortKey(column: 1, collation: value.NoCase, direction: sort.Descending, nulls: sort.NullsFirst),
    sort.SortKey(column: 2, collation: value.RTrim, direction: sort.Ascending, nulls: sort.NullsFirst),
  ]
  tally = run_plain_sort_case("fixed_multi", db, 3, mixed, multi_keys, true, tally)?
  fixed_cases += 1

  let no_keys: List[sort.SortKey] = []
  tally = run_plain_sort_case("fixed_no_keys", db, 3, mixed, no_keys, true, tally)?
  fixed_cases += 1
  tally = run_limit_case("fixed_limit_no_keys", db, 3, mixed, no_keys, true, 4, tally)?
  limit_cases += 1

  let limit_keys: List[sort.SortKey] = [sort.SortKey(column: 1, collation: value.NoCase, direction: sort.Ascending, nulls: sort.NullsFirst)]
  let limit_values: List[Int] = [0, 1, 3, 12, 20, -1]
  for limit_value in limit_values {
    tally = run_limit_case(f"fixed_limit_{limit_value}", db, 3, mixed, limit_keys, true, limit_value, tally)?
    limit_cases += 1
  }

  let empty_keys: List[sort.SortKey] = [sort.SortKey(column: 0, collation: value.Binary, direction: sort.Ascending, nulls: sort.NullsFirst)]
  tally = run_plain_sort_case("empty_sort", db, 2, [], empty_keys, true, tally)?
  fixed_cases += 1
  tally = run_limit_case("empty_limit_2", db, 2, [], empty_keys, true, 2, tally)?
  limit_cases += 1
  tally = run_limit_case("empty_limit_0", db, 2, [], empty_keys, true, 0, tally)?
  limit_cases += 1
  tally = run_limit_case("empty_limit_neg", db, 2, [], empty_keys, true, -1, tally)?
  limit_cases += 1
  tally = run_distinct_case("empty_distinct", db, 2, [], [value.Binary, value.NoCase], tally)?
  distinct_fixed_cases += 1

  let distinct_fixed: List[List[value.Value]] = [
    [value.SqlInt(1), text("a")],
    [value.SqlReal(1.0), text("A")],
    [value.SqlNull, text("a ")],
    [value.SqlNull, text("a")],
    [text("1"), value.SqlInt(0)],
    [value.SqlBlob(bytes.from_text("a")), text("a")],
    [value.SqlReal(-0.0), text("a  ")],
    [value.SqlReal(0.0), text("a ")],
    [value.SqlInt(2), text("")],
    [value.SqlInt(2), text("")],
  ]
  let distinct_collation_sets: List[List[value.Collation]] = [
    [value.Binary, value.Binary],
    [value.NoCase, value.Binary],
    [value.Binary, value.RTrim],
    [value.NoCase, value.RTrim],
    [value.RTrim, value.NoCase],
    [value.RTrim, value.RTrim],
  ]
  var set_index = 0
  while set_index < distinct_collation_sets.len() {
    tally = run_distinct_case(f"fixed_distinct_{set_index}", db, 2, distinct_fixed, distinct_collation_sets[set_index], tally)?
    distinct_fixed_cases += 1
    set_index += 1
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

  var seed = 20261224
  var table_index = 0
  while table_index < 220 {
    let key_draw = draw_below(seed, 3)
    seed = key_draw.state
    let key_count = key_draw.value + 1
    let row_draw = draw_below(seed, 21)
    seed = row_draw.state
    let row_count = row_draw.value + 4
    let width = key_count + 1
    var rows: List[List[value.Value]] = []
    var first_keys: List[value.Value] = []
    var row_index = 0
    while row_index < row_count {
      var row: List[value.Value] = []
      if row_index == row_count - 1 {
        row = first_keys + [value.SqlInt(row_index)]
      } else {
        var column_index = 0
        while column_index < key_count {
          let pick = draw_below(seed, pool.len())
          seed = pick.state
          row += [pool[pick.value]]
          column_index += 1
        }
        if row_index == 0 {
          first_keys = [item for item in row]
        }
        row += [value.SqlInt(row_index)]
      }
      rows += [row]
      row_index += 1
    }

    let default_draw = draw_below(seed, 2)
    seed = default_draw.state
    let use_default_nulls = default_draw.value == 0
    var keys: List[sort.SortKey] = []
    var column_index = 0
    while column_index < key_count {
      let collation_draw = draw_below(seed, 3)
      seed = collation_draw.state
      let collation = if collation_draw.value == 0 {
        value.Binary
      } else if collation_draw.value == 1 {
        value.NoCase
      } else {
        value.RTrim
      }
      let direction_draw = draw_below(seed, 2)
      seed = direction_draw.state
      let direction = if direction_draw.value == 0 { sort.Ascending } else { sort.Descending }
      let nulls_draw = draw_below(seed, 2)
      seed = nulls_draw.state
      let nulls = if use_default_nulls {
        sort.default_nulls(direction)
      } else if nulls_draw.value == 0 {
        sort.NullsFirst
      } else {
        sort.NullsLast
      }
      keys += [sort.SortKey(column: column_index, collation: collation, direction: direction, nulls: nulls)]
      column_index += 1
    }

    tally = run_plain_sort_case(f"random_sort_{table_index}", db, width, rows, keys, !use_default_nulls, tally)?
    order_tables += 1

    let limit_draw = draw_below(seed, 5)
    seed = limit_draw.state
    var limit_value = 0
    if limit_draw.value == 0 {
      limit_value = -1
    } else if limit_draw.value == 1 {
      limit_value = 0
    } else {
      let size_draw = draw_below(seed, row_count + 4)
      seed = size_draw.state
      limit_value = size_draw.value
    }
    tally = run_limit_case(f"random_limit_{table_index}", db, width, rows, keys, !use_default_nulls, limit_value, tally)?
    limit_tables += 1
    table_index += 1
  }

  table_index = 0
  while table_index < 120 {
    let width_draw = draw_below(seed, 3)
    seed = width_draw.state
    let width = width_draw.value + 1
    let row_draw = draw_below(seed, 19)
    seed = row_draw.state
    let row_count = row_draw.value + 2
    var collations_row: List[value.Collation] = []
    var column_index = 0
    while column_index < width {
      let collation_draw = draw_below(seed, 3)
      seed = collation_draw.state
      if collation_draw.value == 0 {
        collations_row += [value.Binary]
      } else if collation_draw.value == 1 {
        collations_row += [value.NoCase]
      } else {
        collations_row += [value.RTrim]
      }
      column_index += 1
    }
    let force_duplicate = table_index % 2 == 0
    let generated_count = if force_duplicate { row_count - 1 } else { row_count }
    var rows: List[List[value.Value]] = []
    var row_index = 0
    while row_index < generated_count {
      var row: List[value.Value] = []
      var column_index = 0
      while column_index < width {
        let pick = draw_below(seed, pool.len())
        seed = pick.state
        row += [pool[pick.value]]
        column_index += 1
      }
      rows += [row]
      row_index += 1
    }
    if force_duplicate {
      let source_draw = draw_below(seed, generated_count)
      seed = source_draw.state
      let source_row = rows[source_draw.value]
      rows += [[item for item in source_row]]
    }
    tally = run_distinct_case(f"random_distinct_{table_index}", db, width, rows, collations_row, tally)?
    distinct_tables += 1
    table_index += 1
  }

  let rc_keys: List[sort.SortKey] = [sort.SortKey(column: 0, collation: value.Binary, direction: sort.Ascending, nulls: sort.NullsFirst)]
  let rows3: List[List[value.Value]] = [[value.SqlInt(3)], [value.SqlInt(1)], [value.SqlInt(2)]]
  let expected3: List[List[value.Value]] = [[value.SqlInt(1)], [value.SqlInt(2)], [value.SqlInt(3)]]
  let rows10: List[List[value.Value]] = [
    [value.SqlInt(5)], [value.SqlInt(1)], [value.SqlInt(4)], [value.SqlInt(2)], [value.SqlInt(3)],
    [value.SqlInt(10)], [value.SqlInt(9)], [value.SqlInt(8)], [value.SqlInt(7)], [value.SqlInt(6)],
  ]

  tally = expect_rows("capacity_sort_exact", collect_sort(rows3, rc_keys, limits(3)), expected3, tally)
  tally = expect_resource_limit("capacity_sort_over", collect_sort(rows3, rc_keys, limits(2)), "sort_rows", tally)
  tally = expect_rows("capacity_sort_zero_limit_empty", collect_sort([], rc_keys, limits(0)), [], tally)
  tally = expect_rows("capacity_limit_exact", collect_limit(rows10, rc_keys, 2, limits(2)), [[value.SqlInt(1)], [value.SqlInt(2)]], tally)
  tally = expect_resource_limit("capacity_limit_over", collect_limit(rows10, rc_keys, 5, limits(2)), "sort_rows", tally)
  tally = expect_resource_limit("capacity_limit_wide", collect_limit(rows10, rc_keys, 100, limits(2)), "sort_rows", tally)
  tally = expect_rows("capacity_limit_zero_rows_limit_zero", collect_limit(rows10, rc_keys, 0, limits(0)), [], tally)
  tally = expect_rows("capacity_limit_one", collect_limit(rows10, rc_keys, 1, limits(1)), [[value.SqlInt(1)]], tally)
  tally = expect_rows("capacity_limit_zero", collect_limit(rows10, rc_keys, 0, limits(10)), [], tally)
  tally = expect_resource_limit("capacity_limit_negative_over", collect_limit(rows3, rc_keys, -1, limits(2)), "sort_rows", tally)
  tally = expect_rows("capacity_limit_negative_exact", collect_limit(rows3, rc_keys, -1, limits(3)), expected3, tally)

  let wide_bad: List[List[value.Value]] = [
    [value.SqlInt(1), value.SqlInt(5)],
    [value.SqlInt(2), value.SqlInt(3)],
    [value.SqlInt(3)],
  ]
  let key_column1: List[sort.SortKey] = [sort.SortKey(column: 1, collation: value.Binary, direction: sort.Ascending, nulls: sort.NullsFirst)]
  let key_column2: List[sort.SortKey] = [sort.SortKey(column: 2, collation: value.Binary, direction: sort.Ascending, nulls: sort.NullsFirst)]
  let key_column_negative: List[sort.SortKey] = [sort.SortKey(column: -1, collation: value.Binary, direction: sort.Ascending, nulls: sort.NullsFirst)]
  tally = expect_mismatch("mismatch_limit_reads_all_zero", collect_limit(wide_bad, key_column1, 0, limits(10)), tally)
  tally = expect_mismatch("mismatch_limit_reads_all_one", collect_limit(wide_bad, key_column1, 1, limits(10)), tally)
  tally = expect_mismatch("mismatch_limit_reads_all_negative", collect_limit(wide_bad, key_column1, -1, limits(10)), tally)
  tally = expect_mismatch("mismatch_sort_late_row", collect_sort(wide_bad, key_column1, limits(10)), tally)
  tally = expect_mismatch("mismatch_sort_column_high", collect_sort(rows3, key_column2, limits(10)), tally)
  tally = expect_mismatch("mismatch_sort_column_negative", collect_sort(rows3, key_column_negative, limits(10)), tally)
  tally = expect_mismatch("mismatch_limit_column_high", collect_limit(rows3, key_column2, 1, limits(10)), tally)
  tally = expect_mismatch("mismatch_limit_column_negative", collect_limit(rows3, key_column_negative, 1, limits(10)), tally)

  let distinct_rows3: List[List[value.Value]] = [[value.SqlInt(1)], [value.SqlInt(2)], [value.SqlInt(3)]]
  tally = expect_rows("capacity_distinct_exact", collect_distinct(distinct_rows3, [value.Binary], limits(3)), distinct_rows3, tally)
  tally = expect_resource_limit("capacity_distinct_over", collect_distinct(distinct_rows3, [value.Binary], limits(2)), "sort_rows", tally)
  let duplicate_rows: List[List[value.Value]] = [[value.SqlInt(1)], [value.SqlReal(1.0)], [value.SqlInt(1)]]
  tally = expect_rows("capacity_distinct_duplicates", collect_distinct(duplicate_rows, [value.Binary], limits(1)), [[value.SqlInt(1)]], tally)
  let distinct_ten: List[List[value.Value]] = [
    [value.SqlInt(0)], [value.SqlInt(1)], [value.SqlInt(0)], [value.SqlInt(1)], [value.SqlInt(0)],
    [value.SqlInt(1)], [value.SqlInt(0)], [value.SqlInt(1)], [value.SqlInt(0)], [value.SqlInt(1)],
  ]
  tally = expect_rows("capacity_distinct_repeats", collect_distinct(distinct_ten, [value.Binary], limits(2)), [[value.SqlInt(0)], [value.SqlInt(1)]], tally)
  let width_two: List[List[value.Value]] = [[value.SqlInt(1), value.SqlInt(2)], [value.SqlInt(3), value.SqlInt(4)]]
  tally = expect_mismatch("mismatch_distinct_few_collations", collect_distinct(width_two, [value.Binary], limits(10)), tally)
  tally = expect_mismatch("mismatch_distinct_many_collations", collect_distinct(width_two, [value.Binary, value.Binary, value.Binary], limits(10)), tally)
  tally = expect_mismatch("mismatch_distinct_zero_collations", collect_distinct(width_two, [], limits(10)), tally)

  let negative_rows: List[List[value.Value]] = [[value.SqlInt(1)], [value.SqlInt(2)]]
  let negative_native = collect_sort(negative_rows, rc_keys, limits(10))?
  let wrong_oracle: List[List[value.Value]] = [[value.SqlInt(2)], [value.SqlInt(1)]]
  let negative_tally = compare_rows("negative_control", negative_native, wrong_oracle, Tally(comparisons: 0, mismatches: 0, reported: 0))
  print f"negative_control: comparisons={negative_tally.comparisons} mismatches={negative_tally.mismatches}"
  if negative_tally.mismatches == 0 {
    print "NEGATIVE CONTROL FAILED"
    exit 1
  }

  print f"fixed_cases={fixed_cases} default_nulls_cases={default_cases} limit_cases={limit_cases} distinct_fixed_cases={distinct_fixed_cases}"
  print f"random_order_tables={order_tables} random_limit_tables={limit_tables} random_distinct_tables={distinct_tables}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches}"
  db.close()?
  if order_tables < 200 {
    print "SORT REFERENCE FAILED: fewer than 200 random order tables"
    exit 1
  }
  if tally.comparisons == 0 {
    print "SORT REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "SORT REFERENCE FAILED"
    exit 1
  }
  print "SORT REFERENCE PASSED"
  exit 0
}
