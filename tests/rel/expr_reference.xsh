##! Reference comparison of src/rel/expr against SQLite 3.54.1 over a table with every column affinity, seeded random expressions, named errors and deliberately failing expectations.

use src.contracts.ast
use src.contracts.failure
use src.contracts.relation
use src.contracts.transaction
use src.contracts.value
use src.rel.value.compare as value_compare
use src.rel.value.number
use src.rel.expr as rel_expr
use src.sql.expression
use sqlite

type SqlCell = Union[Int, Float, Str, Bytes]?
type Bind = Union[Int, Float, Str, Bytes, Bool]?
type Tally = {comparisons: Int, mismatches: Int, reported: Int, random_cases: Int, fixed_cases: Int}
type DrawInt = {value: Int, state: Int}
type GenOut = {sql: Str, state: Int}
type Ucp = {code: Int, next: Int}

pure limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 1000, compound_terms: 1000, columns: 1000, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure text(value_text: Str) -> value.Value {
  value.SqlText(bytes.from_text(value_text))
}

pure blob_bytes(ints: List[Int]) -> value.Value {
  value.SqlBlob(bytes.from_ints(ints) ?? b"")
}

pure to_bind(item: value.Value) -> Bind {
  match item {
    value.SqlNull => null,
    value.SqlInt(integer) => integer,
    value.SqlReal(real_value) => real_value,
    value.SqlText(data) => data.utf8() ?? "",
    value.SqlBlob(data) => data,
  }
}

pure cell_to_value(cell: SqlCell) -> value.Value {
  if cell == null {
    return value.SqlNull
  }
  let dynamic: Any = cell
  if dynamic is Int {
    return value.SqlInt(dynamic)
  }
  if dynamic is Float {
    return value.SqlReal(dynamic)
  }
  if dynamic is Str {
    return value.SqlText(bytes.from_text(dynamic))
  }
  if dynamic is Bytes {
    return value.SqlBlob(dynamic)
  }
  value.SqlNull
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
    value.SqlInt(left_integer) => match right {
      value.SqlInt(right_integer) => left_integer == right_integer
      else => false
    },
    value.SqlReal(left_real) => match right {
      value.SqlReal(right_real) => real_bits(left_real) == real_bits(right_real)
      else => false
    },
    value.SqlText(left_text) => match right {
      value.SqlText(right_text) => left_text == right_text
      else => false
    },
    value.SqlBlob(left_blob) => match right {
      value.SqlBlob(right_blob) => left_blob == right_blob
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

pure sqlite_core(message: Str) -> Str {
  let marker = "SQL logic error: "
  let at = message.find(marker)
  if at != null {
    let start = (at ?? 0) + marker.byte_len()
    if start <= message.byte_len() {
      return message.byte_slice(offset: start)
    }
  }
  message
}

pure dec_negate_guard(integer: Int) -> Int {
  if integer < 0 { -integer } else { integer }
}

pure text_bytes_of(item: value.Value) -> Bytes? {
  match item {
    value.SqlNull => null,
    value.SqlInt(integer) => number.integer_text(integer),
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => data,
      else => b""
    },
    value.SqlText(data) => data,
    value.SqlBlob(data) => data
  }
}

pure c_truncate(data: Bytes) -> Bytes {
  var limit = data.len()
  var index = 0
  while index < data.len() {
    if (data.byte_at(index) ?? 0) == 0 {
      limit = index
      break
    }
    index += 1
  }
  data[..limit]
}

pure utf8_char_count(data: Bytes) -> Int {
  var count = 0
  var index = 0
  while index < data.len() {
    let byte = data.byte_at(index) ?? 0
    if byte.word_and(192) != 128 {
      count += 1
    }
    index += 1
  }
  count
}

pure ascii_lower_code(code: Int) -> Int {
  if code >= 65 and code <= 90 { code + 32 } else { code }
}

pure ascii_upper_code(code: Int) -> Int {
  if code >= 97 and code <= 122 { code - 32 } else { code }
}

pure utf8_read(data: Bytes, pos: Int) -> Ucp {
  let length = data.len()
  if pos >= length {
    return Ucp(code: 0, next: pos)
  }
  let first = data.byte_at(pos) ?? 0
  if first == 0 {
    return Ucp(code: 0, next: pos)
  }
  if first < 128 {
    return Ucp(code: first, next: pos + 1)
  }
  var extra = 0
  if first >= 240 {
    extra = 3
  } else if first >= 224 {
    extra = 2
  } else if first >= 192 {
    extra = 1
  }
  if pos + extra >= length {
    return Ucp(code: first, next: pos + 1)
  }
  var mask = 127
  if extra == 1 {
    mask = 31
  } else if extra == 2 {
    mask = 15
  } else if extra == 3 {
    mask = 7
  }
  var code = first.word_and(mask)
  var offset = 1
  while offset <= extra {
    let continuation = data.byte_at(pos + offset) ?? 0
    code = (code.word_shl(6)).word_or(continuation.word_and(63))
    offset += 1
  }
  Ucp(code: code, next: pos + 1 + extra)
}

pure like_char_equal(pattern_code: Int, subject_code: Int, no_case: Bool) -> Bool {
  if pattern_code == subject_code {
    return true
  }
  if no_case and pattern_code < 128 and subject_code < 128 and ascii_lower_code(pattern_code) == ascii_lower_code(subject_code) {
    return true
  }
  false
}

pure pattern_match(pattern: Bytes, start_pattern: Int, subject: Bytes, start_subject: Int, no_case: Bool, match_all: Int, match_one: Int, match_other: Int, match_set: Int) -> Bool {
  var pattern_pos = start_pattern
  var subject_pos = start_subject
  var running = true
  while running {
    let pattern_ucp = utf8_read(pattern, pattern_pos)
    var c = pattern_ucp.code
    if c == 0 {
      break
    }
    pattern_pos = pattern_ucp.next
    if c == match_all {
      var scan_pos = pattern_pos
      var next_ucp = utf8_read(pattern, scan_pos)
      while next_ucp.code == match_all or (match_one != 0 and next_ucp.code == match_one) {
        if next_ucp.code == match_one {
          let consumed = utf8_read(subject, subject_pos)
          if consumed.code == 0 {
            return false
          }
          subject_pos = consumed.next
        }
        scan_pos = next_ucp.next
        next_ucp = utf8_read(pattern, scan_pos)
      }
      let c_next = next_ucp.code
      if c_next == 0 {
        return true
      }
      var search_code = c_next
      var after = next_ucp.next
      if c_next == match_other {
        if match_set == 0 {
          let escaped_ucp = utf8_read(pattern, next_ucp.next)
          search_code = escaped_ucp.code
          if search_code == 0 {
            return false
          }
          after = escaped_ucp.next
        } else {
          var probe = subject_pos
          while true {
            let probe_ucp = utf8_read(subject, probe)
            if probe_ucp.code == 0 {
              break
            }
            if pattern_match(pattern, scan_pos, subject, probe, no_case, match_all, match_one, match_other, match_set) {
              return true
            }
            probe = probe_ucp.next
          }
          return false
        }
      }
      pattern_pos = after
      var probe = subject_pos
      while true {
        let probe_ucp = utf8_read(subject, probe)
        if probe_ucp.code == 0 {
          break
        }
        if like_char_equal(search_code, probe_ucp.code, no_case) {
          if pattern_match(pattern, pattern_pos, subject, probe_ucp.next, no_case, match_all, match_one, match_other, match_set) {
            return true
          }
        }
        probe = probe_ucp.next
      }
      return false
    }
    var escaped_here = false
    if c == match_other {
      if match_set == 0 {
        let escaped_ucp = utf8_read(pattern, pattern_pos)
        if escaped_ucp.code == 0 {
          return false
        }
        pattern_pos = escaped_ucp.next
        c = escaped_ucp.code
        escaped_here = true
      } else {
        let subject_ucp = utf8_read(subject, subject_pos)
        let subject_code = subject_ucp.code
        if subject_code == 0 {
          return false
        }
        subject_pos = subject_ucp.next
        let set_ucp = utf8_read(pattern, pattern_pos)
        var set_code = set_ucp.code
        pattern_pos = set_ucp.next
        var invert = false
        if set_code == 94 {
          invert = true
          let after_invert = utf8_read(pattern, pattern_pos)
          set_code = after_invert.code
          pattern_pos = after_invert.next
        }
        var seen = false
        if set_code == 93 {
          if subject_code == 93 {
            seen = true
          }
          let after_close = utf8_read(pattern, pattern_pos)
          set_code = after_close.code
          pattern_pos = after_close.next
        }
        var prior = 0
        while set_code != 0 and set_code != 93 {
          if set_code == 45 and pattern_pos < pattern.len() {
            let next_byte = pattern.byte_at(pattern_pos) ?? 0
            if next_byte != 93 and next_byte != 0 and prior > 0 {
              let range_end = utf8_read(pattern, pattern_pos)
              set_code = range_end.code
              pattern_pos = range_end.next
              if subject_code >= prior and subject_code <= set_code {
                seen = true
              }
              prior = 0
              let following = utf8_read(pattern, pattern_pos)
              set_code = following.code
              pattern_pos = following.next
              continue
            }
          }
          if subject_code == set_code {
            seen = true
          }
          prior = set_code
          let following = utf8_read(pattern, pattern_pos)
          set_code = following.code
          pattern_pos = following.next
        }
        if set_code == 0 or (seen and invert) or ((!seen) and (!invert)) {
          return false
        }
        continue
      }
    }
    let subject_ucp = utf8_read(subject, subject_pos)
    let subject_code = subject_ucp.code
    subject_pos = subject_ucp.next
    if c == subject_code {
      continue
    }
    if no_case and c < 128 and subject_code < 128 and ascii_lower_code(c) == ascii_lower_code(subject_code) {
      continue
    }
    if c == match_one and !escaped_here and subject_code != 0 {
      continue
    }
    return false
  }
  subject_pos >= subject.len()
}

pure first_collation(args: List[relation.Operand]) -> value.Collation {
  var index = 0
  while index < args.len() {
    if args[index].collation != null {
      return args[index].collation ?? value.Binary
    }
    index += 1
  }
  value.Binary
}

pure caller_abs(args: List[relation.Operand]) -> Result[value.Value?, failure.DbError] {
  if args.len() != 1 {
    return Err(failure.DbError.Sql(message: "wrong number of arguments to function abs()"))
  }
  let item = args[0].value
  match item {
    value.SqlNull => Ok(value.SqlNull),
    value.SqlInt(integer) => {
      if integer == -9223372036854775807 - 1 {
        return Err(failure.DbError.Sql(message: "integer overflow"))
      }
      Ok(value.SqlInt(dec_negate_guard(integer)))
    },
    value.SqlReal(real_value) => Ok(value.SqlReal(if real_value < 0.0 { -real_value } else { real_value })),
    value.SqlText(data) => {
      let parsed = number.parse_real_text(data).value
      Ok(value.SqlReal(if parsed < 0.0 { -parsed } else { parsed }))
    },
    value.SqlBlob(data) => {
      let parsed = number.parse_real_text(data).value
      Ok(value.SqlReal(if parsed < 0.0 { -parsed } else { parsed }))
    }
  }
}

pure caller_length(args: List[relation.Operand]) -> Result[value.Value?, failure.DbError] {
  if args.len() != 1 {
    return Err(failure.DbError.Sql(message: "wrong number of arguments to function length()"))
  }
  match args[0].value {
    value.SqlNull => Ok(value.SqlNull),
    value.SqlInt(integer) => Ok(value.SqlInt(number.integer_text(integer).len())),
    value.SqlReal(real_value) => match number.real_to_text(real_value) {
      value.SqlText(data) => Ok(value.SqlInt(data.len())),
      else => Ok(value.SqlNull)
    },
    value.SqlText(data) => Ok(value.SqlInt(utf8_char_count(c_truncate(data)))),
    value.SqlBlob(data) => Ok(value.SqlInt(data.len()))
  }
}

pure caller_typeof(args: List[relation.Operand]) -> Result[value.Value?, failure.DbError] {
  if args.len() != 1 {
    return Err(failure.DbError.Sql(message: "wrong number of arguments to function typeof()"))
  }
  let name = match args[0].value {
    value.SqlNull => "null",
    value.SqlInt(_) => "integer",
    value.SqlReal(_) => "real",
    value.SqlText(_) => "text",
    value.SqlBlob(_) => "blob"
  }
  Ok(value.SqlText(bytes.from_text(name)))
}

pure case_transform(data: Bytes, upper: Bool) -> value.Value {
  var codes: List[Int] = []
  var index = 0
  while index < data.len() {
    let byte = data.byte_at(index) ?? 0
    if upper {
      codes += [ascii_upper_code(byte)]
    } else {
      codes += [ascii_lower_code(byte)]
    }
    index += 1
  }
  value.SqlText(bytes.from_ints(codes) ?? b"")
}

pure caller_case(args: List[relation.Operand], upper: Bool) -> Result[value.Value?, failure.DbError] {
  if args.len() != 1 {
    let name = if upper { "upper" } else { "lower" }
    return Err(failure.DbError.Sql(message: "wrong number of arguments to function " + name + "()"))
  }
  if args[0].value == value.SqlNull {
    return Ok(value.SqlNull)
  }
  let data_opt = text_bytes_of(args[0].value)
  let data = data_opt ?? b""
  Ok(case_transform(data, upper))
}

pure caller_nullif(args: List[relation.Operand]) -> Result[value.Value?, failure.DbError] {
  if args.len() != 2 {
    return Err(failure.DbError.Sql(message: "wrong number of arguments to function nullif()"))
  }
  let collation_kind = first_collation(args)
  if value_compare.compare_values(args[0].value, args[1].value, collation_kind) == 0 {
    return Ok(value.SqlNull)
  }
  Ok(args[0].value)
}

pure caller_minmax(args: List[relation.Operand], want_max: Bool) -> Result[value.Value?, failure.DbError] {
  if args.len() == 0 {
    let name = if want_max { "max" } else { "min" }
    return Err(failure.DbError.Sql(message: "wrong number of arguments to function " + name + "()"))
  }
  var saw_null = false
  var index = 0
  while index < args.len() {
    match args[index].value {
      value.SqlNull => saw_null = true,
      else => ()
    }
    index += 1
  }
  if saw_null {
    return Ok(value.SqlNull)
  }
  let collation_kind = first_collation(args)
  var best = 0
  index = 1
  while index < args.len() {
    let order = value_compare.compare_values(args[best].value, args[index].value, collation_kind)
    if want_max {
      if order < 0 { best = index }
    } else {
      if order >= 0 { best = index }
    }
    index += 1
  }
  Ok(args[best].value)
}

pure caller_like(args: List[relation.Operand]) -> Result[value.Value?, failure.DbError] {
  if args.len() != 2 and args.len() != 3 {
    return Err(failure.DbError.Sql(message: "wrong number of arguments to function like()"))
  }
  var match_all = 37
  var match_one = 95
  var match_other = 0
  if args.len() == 3 {
    if value_is_null_operand(args[2].value) {
      return Ok(value.SqlNull)
    }
    let escape_bytes_opt = text_bytes_of(args[2].value)
    let escape_bytes = c_truncate(escape_bytes_opt ?? b"")
    if utf8_char_count(escape_bytes) != 1 {
      return Err(failure.DbError.Sql(message: "ESCAPE expression must be a single character"))
    }
    match_other = utf8_read(escape_bytes, 0).code
    if match_other == match_all {
      match_all = 0
    }
    if match_other == match_one {
      match_one = 0
    }
  }
  let pattern_opt = text_bytes_of(args[0].value)
  let subject_opt = text_bytes_of(args[1].value)
  if pattern_opt == null or subject_opt == null {
    return Ok(value.SqlNull)
  }
  let pattern = c_truncate(pattern_opt ?? b"")
  let subject = c_truncate(subject_opt ?? b"")
  let matched = pattern_match(pattern, 0, subject, 0, true, match_all, match_one, match_other, 0)
  let answer: value.Value = if matched { value.SqlInt(1) } else { value.SqlInt(0) }
  Ok(answer)
}

pure caller_glob(args: List[relation.Operand]) -> Result[value.Value?, failure.DbError] {
  if args.len() != 2 {
    return Err(failure.DbError.Sql(message: "wrong number of arguments to function glob()"))
  }
  let pattern_opt = text_bytes_of(args[0].value)
  let subject_opt = text_bytes_of(args[1].value)
  if pattern_opt == null or subject_opt == null {
    return Ok(value.SqlNull)
  }
  let pattern = c_truncate(pattern_opt ?? b"")
  let subject = c_truncate(subject_opt ?? b"")
  let matched = pattern_match(pattern, 0, subject, 0, false, 42, 63, 91, 91)
  let answer: value.Value = if matched { value.SqlInt(1) } else { value.SqlInt(0) }
  Ok(answer)
}

pure value_is_null_operand(item: value.Value) -> Bool {
  match item {
    value.SqlNull => true,
    value.SqlReal(real_value) => number.real_is_nan(real_value),
    else => false
  }
}

proc random_functions(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[value.Value?, failure.DbError] {
  if name == "abs" { return caller_abs(args) }
  if name == "length" { return caller_length(args) }
  if name == "typeof" { return caller_typeof(args) }
  if name == "upper" { return caller_case(args, true) }
  if name == "lower" { return caller_case(args, false) }
  if name == "nullif" { return caller_nullif(args) }
  if name == "min" { return caller_minmax(args, false) }
  if name == "max" { return caller_minmax(args, true) }
  if name == "like" { return caller_like(args) }
  if name == "glob" { return caller_glob(args) }
  Ok(null)
}

pure json_mapping(extract_text: Bool, document: Str, path: Str) -> Result[value.Value, failure.DbError] {
  if document == "{\"a\":1}" {
    if path == "$.a" or path == "a" {
      if extract_text {
        return Ok(value.SqlInt(1))
      }
      return Ok(text("1"))
    }
    if path == "$" {
      if extract_text {
        return Ok(text(document))
      }
      return Ok(text(document))
    }
    return Ok(value.SqlNull)
  }
  if document == "{\"a\":{\"b\":\"x\"}}" {
    if path == "$.a" or path == "a" {
      return Ok(text("{\"b\":\"x\"}"))
    }
    if path == "$.a.b" or path == "a.b" {
      if extract_text {
        return Ok(text("x"))
      }
      return Ok(text("\"x\""))
    }
    return Ok(value.SqlNull)
  }
  if document == "[1,2,3]" {
    if path == "$[0]" or path == "[0]" {
      if extract_text {
        return Ok(value.SqlInt(1))
      }
      return Ok(text("1"))
    }
    if path == "$[1]" or path == "[1]" {
      if extract_text {
        return Ok(value.SqlInt(2))
      }
      return Ok(text("2"))
    }
    return Ok(value.SqlNull)
  }
  if document == "{\"a\":\"Abc\"}" {
    if path == "$.a" or path == "a" {
      if extract_text {
        return Ok(text("Abc"))
      }
      return Ok(text("\"Abc\""))
    }
    return Ok(value.SqlNull)
  }
  if document == "\"str\"" {
    if path == "$" {
      if extract_text {
        return Ok(text("str"))
      }
      return Ok(text("\"str\""))
    }
    return Ok(value.SqlNull)
  }
  Err(failure.DbError.Sql(message: "malformed JSON"))
}

pure wrapped_operand(item: value.Value?) -> relation.Operand? {
  if item == null { return null }
  let operand: relation.Operand? = relation.Operand(value: item ?? value.SqlNull, affinity: value.NoAffinity, collation: null, explicit: false, json: false)
  operand
}

proc fixed_functions(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[relation.Operand?, failure.DbError] {
  if name == "->" or name == "->>" {
    if args.len() != 2 {
      let label = if name == "->>" { "->>" } else { "->" }
      return Err(failure.DbError.Sql(message: "wrong number of arguments to function " + label + "()"))
    }
    if value_is_null_operand(args[0].value) or value_is_null_operand(args[1].value) {
      return Ok(wrapped_operand(value.SqlNull))
    }
    let left_opt = text_bytes_of(args[0].value)
    let right_opt = text_bytes_of(args[1].value)
    if left_opt == null or right_opt == null {
      return Ok(wrapped_operand(value.SqlNull))
    }
    let left_text = (left_opt ?? b"").utf8() ?? ""
    let path_text = (right_opt ?? b"").utf8() ?? ""
    let mapped = json_mapping(name == "->>", left_text, path_text)?
    let optional: value.Value? = mapped
    return Ok(wrapped_operand(optional))
  }
  if name == "match" {
    return Err(failure.DbError.Sql(message: "unable to use function MATCH in the requested context"))
  }
  if name == "regexp" {
    return Ok(null)
  }
  let computed = random_functions(name, args, facts)?
  return Ok(wrapped_operand(computed))
}

proc random_caller(name: Str, args: List[relation.Operand], facts: relation.Facts) -> Result[relation.Operand?, failure.DbError] {
  let computed = random_functions(name, args, facts)?
  Ok(wrapped_operand(computed))
}

proc runner_empty(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Ok([])
}

proc runner_exists_checked(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  if row_limit == 1 and outer.scopes.len() == 1 and outer.rows.len() == 1 and outer.rows[0].len() == 10 {
    return Ok([[value.SqlInt(1)]])
  }
  Ok([])
}

proc runner_scalar_checked(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  if row_limit == 1 {
    return Ok([[value.SqlInt(40 + row_limit)]])
  }
  Ok([])
}

proc runner_in_rows(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  if row_limit == 1000 {
    return Ok([[text("a")], [text("b")], [value.SqlNull]])
  }
  Ok([])
}

proc runner_table_one(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  if row_limit == 1000 {
    return Ok([[value.SqlInt(2)]])
  }
  Ok([])
}

proc runner_table_pair(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  if row_limit == 1000 {
    return Ok([[value.SqlInt(1), value.SqlInt(2)]])
  }
  Ok([])
}

proc runner_row_pair(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  if row_limit == 1000 {
    return Ok([[value.SqlInt(1), value.SqlInt(2)]])
  }
  Ok([])
}

proc runner_scalar_pair(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  if row_limit == 1 {
    return Ok([[value.SqlInt(1), value.SqlInt(2)]])
  }
  Ok([])
}

proc runner_error(select: ast.Select, outer: relation.Env, row_limit: Int) -> Result[List[List[value.Value]], failure.DbError] {
  Err(failure.DbError.Sql(message: "runner failed"))
}

pure scope_columns() -> List[relation.ScopeColumn] {
  [
    relation.ScopeColumn(source: "t", name: "c_text", affinity: value.TextAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: "t", name: "c_num", affinity: value.NumericAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: "t", name: "c_int", affinity: value.IntegerAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: "t", name: "c_real", affinity: value.RealAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: "t", name: "c_blob", affinity: value.BlobAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: "t", name: "c_none", affinity: value.BlobAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: "t", name: "c_nocase", affinity: value.TextAffinity, collation: value.NoCase, hidden: false, rowid: false),
    relation.ScopeColumn(source: "t", name: "c_rtrim", affinity: value.TextAffinity, collation: value.RTrim, hidden: false, rowid: false),
    relation.ScopeColumn(source: "t", name: "c_json", affinity: value.TextAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: "t", name: "rowid", affinity: value.IntegerAffinity, collation: value.Binary, hidden: false, rowid: true),
  ]
}

pure make_env(row: List[value.Value], rowid: Int, params: List[value.Value]) -> relation.Env {
  var mut_row: List[value.Value] = [item for item in row]
  mut_row += [value.SqlInt(rowid)]
  relation.Env(scopes: [relation.Scope(columns: scope_columns())], rows: [mut_row], parameters: params, facts: relation.Facts(last_rowid: rowid, changes: 2, total_changes: 3, now_ms: 1700000000000), limits: limits())
}

pure nested_scope_env() -> relation.Env {
  let inner_cols: List[relation.ScopeColumn] = [
    relation.ScopeColumn(source: "i1", name: "a", affinity: value.NumericAffinity, collation: value.Binary, hidden: false, rowid: false),
  ]
  let outer_cols: List[relation.ScopeColumn] = [
    relation.ScopeColumn(source: "o1", name: "a", affinity: value.TextAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: "o1", name: "b", affinity: value.TextAffinity, collation: value.Binary, hidden: false, rowid: false),
  ]
  relation.Env(scopes: [relation.Scope(columns: inner_cols), relation.Scope(columns: outer_cols)], rows: [[value.SqlInt(1)], [text("outer"), text("outerb")]], parameters: [], facts: relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0), limits: limits())
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state_in: Int, bound: Int) -> DrawInt {
  let state = next_random(state_in)
  DrawInt(value: state % bound, state: state)
}

pure make_tally() -> Tally {
  Tally(comparisons: 0, mismatches: 0, reported: 0, random_cases: 0, fixed_cases: 0)
}

pure cell_string(cell: SqlCell) -> Str {
  if cell == null {
    return ""
  }
  let dynamic: Any = cell
  if dynamic is Str {
    return dynamic
  }
  ""
}

proc compare_outcome(label: Str, expression_text: Str, native: Result[relation.Operand, failure.DbError], oracle_ok: Bool, oracle_value: value.Value, oracle_error: Str, tally_in: Tally) -> Tally {
  var tally = tally_in
  tally.comparisons += 1
  match native {
    Ok(operand) => {
      if oracle_ok {
        if !same_value(operand.value, oracle_value) {
          tally.mismatches += 1
          if tally.reported < 8 {
            tally.reported += 1
            print f"MISMATCH {label}: {expression_text} native={show_value(operand.value)} sqlite={show_value(oracle_value)}"
          }
        }
      } else {
        tally.mismatches += 1
        if tally.reported < 8 {
          tally.reported += 1
          print f"MISMATCH {label}: {expression_text} native={show_value(operand.value)} sqlite_error={oracle_error}"
        }
      }
    }
    Err(error_value) => match error_value {
      failure.DbError.Sql {message} => {
        if oracle_ok {
          tally.mismatches += 1
          if tally.reported < 8 {
            tally.reported += 1
            print f"MISMATCH {label}: {expression_text} native_error={message} sqlite={show_value(oracle_value)}"
          }
        } else if message != oracle_error {
          tally.mismatches += 1
          if tally.reported < 8 {
            tally.reported += 1
            print f"MISMATCH {label}: {expression_text} native_error={message} sqlite_error={oracle_error}"
          }
        }
      },
      else => {
        tally.mismatches += 1
        if tally.reported < 8 {
          tally.reported += 1
          print f"MISMATCH {label}: {expression_text} native_non_sql_error sqlite_error={oracle_error}"
        }
      }
    }
  }
  tally
}

proc run_fixed_full(label: Str, db, sql_text: Str, oracle_sql: Str, binds: List[Bind], environment: relation.Env, functions: relation.FunctionCaller, runner: relation.QueryRunner, tally_in: Tally) -> Tally {
  var tally = tally_in
  tally.fixed_cases += 1
  let native: Result[relation.Operand, failure.DbError] = match expression.parse_expression(sql_text, limits()) {
    Ok(parsed) => rel_expr.evaluate(parsed, environment, functions, runner)
    Err(error_value) => Err(error_value)
  }
  var oracle_ok = false
  var oracle_value = value.SqlNull
  var oracle_error = ""
  match db.query(oracle_sql, binds) {
    Ok(result) => {
      if result.rows.len() == 0 {
        oracle_error = "oracle returned no rows"
      } else {
        oracle_ok = true
        oracle_value = cell_to_value(result.rows[0][0])
      }
    }
    Err(error_value) => {
      oracle_error = sqlite_core(error_value.message)
    }
  }
  compare_outcome(label, sql_text, native, oracle_ok, oracle_value, oracle_error, tally)
}

proc run_fixed_free(label: Str, db, sql_text: Str, binds: List[Bind], environment: relation.Env, functions: relation.FunctionCaller, runner: relation.QueryRunner, tally_in: Tally) -> Tally {
  run_fixed_full(label, db, sql_text, "SELECT " + sql_text, binds, environment, functions, runner, tally_in)
}

proc run_fixed_table(label: Str, db, sql_text: Str, environment: relation.Env, functions: relation.FunctionCaller, runner: relation.QueryRunner, tally_in: Tally) -> Tally {
  let oracle_sql = "SELECT " + sql_text + " FROM t WHERE rowid = 1"
  run_fixed_full(label, db, sql_text, oracle_sql, [], environment, functions, runner, tally_in)
}

proc expect_named_error(label: Str, expected: Str, sql_text: Str, environment: relation.Env, functions: relation.FunctionCaller, runner: relation.QueryRunner, tally_in: Tally) -> Tally {
  var tally = tally_in
  tally.comparisons += 1
  let outcome: Result[relation.Operand, failure.DbError] = match expression.parse_expression(sql_text, limits()) {
    Ok(parsed) => rel_expr.evaluate(parsed, environment, functions, runner)
    Err(error_value) => Err(error_value)
  }
  match outcome {
    Ok(_) => {
      tally.mismatches += 1
      if tally.reported < 8 {
        tally.reported += 1
        print f"MISMATCH {label}: expected error [{expected}] but succeeded"
      }
    }
    Err(error_value) => match error_value {
      failure.DbError.Sql {message} => {
        if message != expected {
          tally.mismatches += 1
          if tally.reported < 8 {
            tally.reported += 1
            print f"MISMATCH {label}: expected [{expected}] got [{message}]"
          }
        }
      },
      else => {
        tally.mismatches += 1
        if tally.reported < 8 {
          tally.reported += 1
          print f"MISMATCH {label}: expected Sql error [{expected}]"
        }
      }
    }
  }
  tally
}

const ATOMS: List[Str] = [
  "c_text", "c_num", "c_int", "c_real", "c_blob", "c_none", "c_nocase", "c_rtrim", "c_json",
  "rowid", "_rowid_", "oid", "t.c_int", "main.t.c_text", "\"c_text\"", "\"nosuch\"", "\"lit\"",
  "NULL", "TRUE", "FALSE", "0", "1", "2", "-1", "-2", "7", "-7", "3", "100",
  "0.0", "1.0", "-0.5", "2.5", "0.25", "-9223372036854775808",
  "'1'", "'abc'", "'A'", "'a'", "'a '", "'A '", "'a  '", "''", "'1.5'", "'0'",
  "'%a%'", "'a_'", "'a_c'", "'a%c'", "'A%c'", "'[a-c]'", "'a*c'", "'a?c'",
  "'!'", "'#'", "'xy'", "'é'", "'{\"a\":1}'", "'{\"a\":\"Abc\"}'", "'[1,2,3]'",
  "X'6162'", "X'31'", "X''", "X'00'", "X'41'", "X'20'", "?1", "?2"
]

const ARITH_OPS: List[Str] = ["+", "-", "*", "/", "%", "&", "|", "<<", ">>", "||"]
const COMPARE_OPS: List[Str] = ["=", "==", "<>", "!=", "<", "<=", ">", ">=", "IS", "IS NOT"]
const COLLATION_NAMES: List[Str] = ["BINARY", "NOCASE", "RTRIM", "nocase", "binary"]
const CAST_TYPES: List[Str] = ["TEXT", "INTEGER", "REAL", "BLOB", "NUMERIC", "VARCHAR(10)", "DECIMAL(10,2)"]
const ONE_ARG_FUNCS: List[Str] = ["abs", "length", "typeof", "upper", "lower"]
const TWO_ARG_FUNCS: List[Str] = ["nullif", "min", "max"]
const TRUTH_TESTS: List[Str] = [" IS TRUE", " IS NOT TRUE", " IS FALSE", " IS NOT FALSE"]

pure pick_sql(items: List[Str], state_in: Int) -> GenOut {
  let draw = draw_below(state_in, items.len())
  GenOut(sql: items[draw.value], state: draw.state)
}

pure gen_unary(state_in: Int, depth: Int) -> GenOut {
  let choice = draw_below(state_in, 6)
  let inner = gen_expr(choice.state, depth - 1)
  let sql = if choice.value == 0 {
    "(-" + inner.sql + ")"
  } else if choice.value == 1 {
    "(+" + inner.sql + ")"
  } else if choice.value == 2 {
    "(~" + inner.sql + ")"
  } else if choice.value == 3 {
    "(NOT " + inner.sql + ")"
  } else if choice.value == 4 {
    "(" + inner.sql + " IS NULL)"
  } else {
    "(" + inner.sql + " IS NOT NULL)"
  }
  GenOut(sql: sql, state: inner.state)
}

pure gen_arith(state_in: Int, depth: Int) -> GenOut {
  let op_pick = pick_sql(ARITH_OPS, state_in)
  let left = gen_expr(op_pick.state, depth - 1)
  let right = gen_expr(left.state, depth - 1)
  GenOut(sql: "(" + left.sql + " " + op_pick.sql + " " + right.sql + ")", state: right.state)
}

pure gen_compare(state_in: Int, depth: Int) -> GenOut {
  let op_pick = pick_sql(COMPARE_OPS, state_in)
  let left = gen_expr(op_pick.state, depth - 1)
  let right = gen_expr(left.state, depth - 1)
  GenOut(sql: "(" + left.sql + " " + op_pick.sql + " " + right.sql + ")", state: right.state)
}

pure gen_logical(state_in: Int, depth: Int) -> GenOut {
  let choice = draw_below(state_in, 2)
  let op = if choice.value == 0 { " AND " } else { " OR " }
  let left = gen_expr(choice.state, depth - 1)
  let right = gen_expr(left.state, depth - 1)
  GenOut(sql: "(" + left.sql + op + right.sql + ")", state: right.state)
}

pure gen_pattern(state_in: Int, depth: Int) -> GenOut {
  let choice = draw_below(state_in, 6)
  let subject = gen_expr(choice.state, depth - 1)
  let pattern = gen_expr(subject.state, depth - 1)
  var state = pattern.state
  let sql = if choice.value == 0 {
    "(" + subject.sql + " LIKE " + pattern.sql + ")"
  } else if choice.value == 1 {
    "(" + subject.sql + " NOT LIKE " + pattern.sql + ")"
  } else if choice.value == 2 {
    "(" + subject.sql + " GLOB " + pattern.sql + ")"
  } else if choice.value == 3 {
    "(" + subject.sql + " NOT GLOB " + pattern.sql + ")"
  } else {
    let escape = gen_expr(state, depth - 1)
    state = escape.state
    let clause = if choice.value == 4 { " LIKE " } else { " NOT LIKE " }
    "(" + subject.sql + clause + pattern.sql + " ESCAPE " + escape.sql + ")"
  }
  GenOut(sql: sql, state: state)
}

pure gen_between(state_in: Int, depth: Int) -> GenOut {
  let choice = draw_below(state_in, 2)
  let subject = gen_expr(choice.state, depth - 1)
  let low = gen_expr(subject.state, depth - 1)
  let high = gen_expr(low.state, depth - 1)
  let op = if choice.value == 0 { " BETWEEN " } else { " NOT BETWEEN " }
  GenOut(sql: "(" + subject.sql + op + low.sql + " AND " + high.sql + ")", state: high.state)
}

pure gen_in_list(state_in: Int, depth: Int) -> GenOut {
  let count_draw = draw_below(state_in, 4)
  let count = count_draw.value
  let subject = gen_expr(count_draw.state, depth - 1)
  var state = subject.state
  var items: List[Str] = []
  var index = 0
  while index < count {
    let item = gen_expr(state, depth - 1)
    state = item.state
    items += [item.sql]
    index += 1
  }
  let negated = draw_below(state, 2)
  state = negated.state
  let op = if negated.value == 0 { " IN (" } else { " NOT IN (" }
  GenOut(sql: "(" + subject.sql + op + items.join(", ") + "))", state: state)
}

pure gen_case(state_in: Int, depth: Int) -> GenOut {
  let choice = draw_below(state_in, 2)
  var state = choice.state
  var body = "CASE"
  if choice.value == 0 {
    let arm_count_draw = draw_below(state, 2)
    state = arm_count_draw.state
    let arm_count = arm_count_draw.value + 1
    var index = 0
    while index < arm_count {
      let condition = gen_expr(state, depth - 1)
      state = condition.state
      let result = gen_expr(state, depth - 1)
      state = result.state
      body = body + " WHEN " + condition.sql + " THEN " + result.sql
      index += 1
    }
  } else {
    let subject = gen_expr(state, depth - 1)
    state = subject.state
    body = body + " " + subject.sql
    let arm_count_draw = draw_below(state, 2)
    state = arm_count_draw.state
    let arm_count = arm_count_draw.value + 1
    var index = 0
    while index < arm_count {
      let condition = gen_expr(state, depth - 1)
      state = condition.state
      let result = gen_expr(state, depth - 1)
      state = result.state
      body = body + " WHEN " + condition.sql + " THEN " + result.sql
      index += 1
    }
  }
  let else_draw = draw_below(state, 2)
  state = else_draw.state
  if else_draw.value == 0 {
    let fallback = gen_expr(state, depth - 1)
    state = fallback.state
    body = body + " ELSE " + fallback.sql
  }
  GenOut(sql: "(" + body + " END)", state: state)
}

pure gen_cast(state_in: Int, depth: Int) -> GenOut {
  let type_pick = pick_sql(CAST_TYPES, state_in)
  let inner = gen_expr(type_pick.state, depth - 1)
  GenOut(sql: "(CAST(" + inner.sql + " AS " + type_pick.sql + "))", state: inner.state)
}

pure gen_collate(state_in: Int, depth: Int) -> GenOut {
  let name_pick = pick_sql(COLLATION_NAMES, state_in)
  let inner = gen_expr(name_pick.state, depth - 1)
  GenOut(sql: "(" + inner.sql + " COLLATE " + name_pick.sql + ")", state: inner.state)
}

pure gen_function_one(state_in: Int, depth: Int) -> GenOut {
  let name_pick = pick_sql(ONE_ARG_FUNCS, state_in)
  let arg = gen_expr(name_pick.state, depth - 1)
  GenOut(sql: "(" + name_pick.sql + "(" + arg.sql + "))", state: arg.state)
}

pure gen_function_two(state_in: Int, depth: Int) -> GenOut {
  let name_pick = pick_sql(TWO_ARG_FUNCS, state_in)
  let first = gen_expr(name_pick.state, depth - 1)
  let second = gen_expr(first.state, depth - 1)
  GenOut(sql: "(" + name_pick.sql + "(" + first.sql + ", " + second.sql + "))", state: second.state)
}

pure gen_direct_like(state_in: Int, depth: Int) -> GenOut {
  let arity = draw_below(state_in, 2)
  let pattern = gen_expr(arity.state, depth - 1)
  let subject = gen_expr(pattern.state, depth - 1)
  var state = subject.state
  if arity.value == 0 {
    return GenOut(sql: "(like(" + pattern.sql + ", " + subject.sql + "))", state: state)
  }
  let escape = gen_expr(state, depth - 1)
  state = escape.state
  GenOut(sql: "(like(" + pattern.sql + ", " + subject.sql + ", " + escape.sql + "))", state: state)
}

pure gen_direct_glob(state_in: Int, depth: Int) -> GenOut {
  let pattern = gen_expr(state_in, depth - 1)
  let subject = gen_expr(pattern.state, depth - 1)
  GenOut(sql: "(glob(" + pattern.sql + ", " + subject.sql + "))", state: subject.state)
}

pure gen_truth_test(state_in: Int, depth: Int) -> GenOut {
  let choice = draw_below(state_in, 4)
  let subject = gen_expr(choice.state, depth - 1)
  GenOut(sql: "(" + subject.sql + TRUTH_TESTS[choice.value] + ")", state: subject.state)
}

pure gen_postfix_null(state_in: Int, depth: Int) -> GenOut {
  let choice = draw_below(state_in, 2)
  let subject = gen_expr(choice.state, depth - 1)
  let word = if choice.value == 0 { " ISNULL" } else { " NOTNULL" }
  GenOut(sql: "(" + subject.sql + word + ")", state: subject.state)
}

pure gen_expr(state_in: Int, depth: Int) -> GenOut {
  if depth <= 0 {
    return pick_sql(ATOMS, state_in)
  }
  let kind_draw = draw_below(state_in, 24)
  let kind = kind_draw.value
  let state = kind_draw.state
  if kind < 5 {
    return pick_sql(ATOMS, state)
  }
  if kind == 5 {
    return gen_unary(state, depth)
  }
  if kind == 6 or kind == 7 or kind == 8 {
    return gen_arith(state, depth)
  }
  if kind == 9 or kind == 10 {
    return gen_compare(state, depth)
  }
  if kind == 11 {
    return gen_logical(state, depth)
  }
  if kind == 12 or kind == 13 {
    return gen_pattern(state, depth)
  }
  if kind == 14 {
    return gen_between(state, depth)
  }
  if kind == 15 {
    return gen_in_list(state, depth)
  }
  if kind == 16 {
    return gen_case(state, depth)
  }
  if kind == 17 {
    return gen_cast(state, depth)
  }
  if kind == 18 {
    return gen_collate(state, depth)
  }
  if kind == 19 {
    return gen_function_one(state, depth)
  }
  if kind == 20 {
    return gen_function_two(state, depth)
  }
  if kind == 21 {
    return gen_direct_like(state, depth)
  }
  if kind == 22 {
    return gen_direct_glob(state, depth)
  }
  if kind == 23 {
    let truth_draw = draw_below(state, 2)
    if truth_draw.value == 0 {
      return gen_truth_test(truth_draw.state, depth)
    }
    return gen_postfix_null(truth_draw.state, depth)
  }
  gen_unary(state, depth)
}

proc run_random_case(db, label_id: Int, sql_text: Str, row_index: Int, envs: List[relation.Env], tally_in: Tally) -> Tally {
  var tally = tally_in
  tally.random_cases += 1
  let native: Result[relation.Operand, failure.DbError] = match expression.parse_expression(sql_text, limits()) {
    Ok(parsed) => rel_expr.evaluate(parsed, envs[row_index], random_caller, runner_empty)
    Err(error_value) => Err(error_value)
  }
  let rowid = row_index + 1
  let query_sql = "SELECT " + sql_text + " FROM t WHERE rowid = ?3"
  let binds: List[Bind] = [7, "Ab", rowid]
  var oracle_ok = false
  var oracle_value = value.SqlNull
  var oracle_error = ""
  match db.query(query_sql, binds) {
    Ok(result) => {
      if result.rows.len() == 0 {
        oracle_error = "oracle returned no rows"
      } else {
        oracle_ok = true
        oracle_value = cell_to_value(result.rows[0][0])
      }
    }
    Err(error_value) => {
      oracle_error = sqlite_core(error_value.message)
    }
  }
  compare_outcome(f"random_{label_id}", sql_text, native, oracle_ok, oracle_value, oracle_error, tally)
}

pure ambiguous_env() -> relation.Env {
  let cols: List[relation.ScopeColumn] = [
    relation.ScopeColumn(source: "a", name: "x", affinity: value.NumericAffinity, collation: value.Binary, hidden: false, rowid: false),
    relation.ScopeColumn(source: "b", name: "x", affinity: value.TextAffinity, collation: value.Binary, hidden: false, rowid: false),
  ]
  relation.Env(scopes: [relation.Scope(columns: cols)], rows: [[value.SqlInt(1), text("x")]], parameters: [], facts: relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0), limits: limits())
}

proc run_fixed_table_row(label: Str, db, sql_text: Str, rowid: Int, environment: relation.Env, functions: relation.FunctionCaller, runner: relation.QueryRunner, tally_in: Tally) -> Tally {
  let oracle_sql = "SELECT " + sql_text + " FROM t WHERE rowid = " + f"{rowid}"
  run_fixed_full(label, db, sql_text, oracle_sql, [], environment, functions, runner, tally_in)
}

proc run_fixed_cases(db, env1: relation.Env, env2: relation.Env, tally_in: Tally) -> Tally {
  var tally = tally_in
  let fixed: relation.FunctionCaller = fixed_functions
  let none: relation.QueryRunner = runner_empty
  let amb = ambiguous_env()

  tally = expect_named_error("named_no_such_column", "no such column: x", "x", env1, fixed, none, tally)
  tally = run_fixed_full("no_such_column", db, "x", "SELECT x FROM t", [], env1, fixed, none, tally)
  tally = expect_named_error("named_ambiguous_column", "ambiguous column name: x", "x", amb, fixed, none, tally)
  tally = run_fixed_full("ambiguous_column", db, "x", "SELECT x FROM (SELECT 1 AS x) a, (SELECT 2 AS x) b", [], amb, fixed, none, tally)
  tally = run_fixed_full("no_such_qualified", db, "t.nope", "SELECT t.nope FROM t", [], env1, fixed, none, tally)
  tally = run_fixed_table("double_quoted_fallback", db, "\"x\"", env1, fixed, none, tally)
  tally = run_fixed_table("double_quoted_column", db, "\"c_text\"", env1, fixed, none, tally)
  tally = run_fixed_table("qualified_main", db, "main.t.c_text", env1, fixed, none, tally)
  tally = run_fixed_table("qualified_table_col", db, "t.c_int", env1, fixed, none, tally)
  tally = run_fixed_table("rowid_plain", db, "rowid", env1, fixed, none, tally)
  tally = run_fixed_table("rowid_underscore", db, "_rowid_", env1, fixed, none, tally)
  tally = run_fixed_table("rowid_oid", db, "oid", env1, fixed, none, tally)

  tally = run_fixed_free("aff_text_number", db, "'1' = 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("aff_empty_list", db, "1 IN ()", [], env1, fixed, none, tally)
  tally = run_fixed_table("aff_c_text_eq_1", db, "c_text = 1", env1, fixed, none, tally)
  tally = run_fixed_table("aff_c_int_eq_text", db, "c_int = '1'", env1, fixed, none, tally)
  tally = run_fixed_table("aff_c_num_eq_text", db, "c_num = '1'", env1, fixed, none, tally)
  tally = run_fixed_table("aff_c_real_eq_1", db, "c_real = 1", env1, fixed, none, tally)
  tally = run_fixed_table("aff_blob_eq_text", db, "c_blob = 'ab'", env1, fixed, none, tally)
  tally = run_fixed_table("aff_blob_eq_blob", db, "c_blob = X'6162'", env1, fixed, none, tally)
  tally = run_fixed_table("aff_none_eq_text", db, "c_none = '1'", env1, fixed, none, tally)
  tally = run_fixed_table("aff_none_eq_int", db, "c_none = 1", env1, fixed, none, tally)
  tally = run_fixed_table("coll_nocase_col", db, "c_nocase = 'abc'", env1, fixed, none, tally)
  tally = run_fixed_table("coll_nocase_binary_override", db, "c_nocase = 'abc' COLLATE BINARY", env1, fixed, none, tally)
  tally = run_fixed_table("coll_rtrim_col", db, "c_rtrim = 'a'", env1, fixed, none, tally)
  tally = run_fixed_table("coll_rtrim_exact", db, "c_rtrim = 'a  '", env1, fixed, none, tally)
  tally = run_fixed_table("coll_is_text", db, "c_text IS '1'", env1, fixed, none, tally)
  tally = run_fixed_table("coll_is_int", db, "c_text IS 1", env1, fixed, none, tally)
  tally = run_fixed_table("coll_is_int_text", db, "c_int IS '1'", env1, fixed, none, tally)
  tally = run_fixed_table("coll_is_int_text_false", db, "c_int IS '2'", env1, fixed, none, tally)
  tally = run_fixed_table("coll_unary_plus", db, "(+c_int) = '1'", env1, fixed, none, tally)
  tally = run_fixed_table("coll_upper_explicit", db, "upper('a' COLLATE NOCASE) = 'A'", env1, fixed, none, tally)
  tally = run_fixed_table("coll_concat_explicit", db, "('a' COLLATE NOCASE || '') = 'A'", env1, fixed, none, tally)

  tally = run_fixed_free("cast_text_number", db, "CAST(1 AS TEXT) = 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_int_text", db, "CAST('1' AS INTEGER) = 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_int_result", db, "CAST('1' AS INTEGER)", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_real_result", db, "CAST('1.5' AS REAL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_abc_int", db, "CAST('abc' AS INTEGER)", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_null", db, "CAST(NULL AS TEXT)", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_real_int", db, "CAST(1.9 AS INTEGER)", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_numeric_int", db, "CAST('2' AS NUMERIC)", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_numeric_real", db, "CAST('2.0' AS NUMERIC)", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_quoted_type", db, "CAST(1 AS \"TEXT\") = 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_varchar", db, "CAST(1 AS VARCHAR(10))", [], env1, fixed, none, tally)
  tally = run_fixed_free("cast_decimal", db, "CAST(1 AS DECIMAL(10,2))", [], env1, fixed, none, tally)
  tally = run_fixed_free("collation_unknown_error", db, "'a' = 'a' COLLATE NOPE", [], env1, fixed, none, tally)

  tally = run_fixed_free("truth_null_true", db, "NULL IS TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_null_not_true", db, "NULL IS NOT TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_null_false", db, "NULL IS FALSE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_null_not_false", db, "NULL IS NOT FALSE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_true_is_true", db, "TRUE IS TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_false_not_true", db, "FALSE IS NOT TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_two_true", db, "2 IS TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_text_zero", db, "'0' IS TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_text_word", db, "'abc' IS TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_zero_false", db, "0 IS FALSE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_text_one", db, "'1' IS TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_two_not_true", db, "2 IS NOT TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_true_is_one", db, "TRUE IS 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_true_is_text_one", db, "TRUE IS '1'", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_null_is_null", db, "NULL IS NULL", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_null_is_one", db, "NULL IS 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("truth_one_is_null", db, "1 IS NULL", [], env1, fixed, none, tally)

  tally = run_fixed_free("like_basic_match", db, "'abc' LIKE 'a%'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_case_insensitive", db, "'abc' LIKE 'A%'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_underscore_short", db, "'abc' LIKE 'a_'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_underscore_full", db, "'abc' LIKE 'a__'", [], env1, fixed, none, tally)
  tally = run_fixed_free("not_like", db, "'abc' NOT LIKE 'd%'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_null_pattern", db, "'abc' LIKE NULL", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_null_subject", db, "NULL LIKE 'a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_escape_percent", db, "'a%c' LIKE 'a!%c' ESCAPE '!'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_escape_percent_miss", db, "'abc' LIKE 'a!%c' ESCAPE '!'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_escape_underscore", db, "'a_c' LIKE 'a!_c' ESCAPE '!'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_escape_underscore_miss", db, "'a_c' LIKE 'a!%c' ESCAPE '!'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_escape_error", db, "'a' LIKE 'a' ESCAPE 'xy'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_escape_empty", db, "'a' LIKE 'a' ESCAPE ''", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_escape_null", db, "'a' LIKE 'a' ESCAPE NULL", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_escape_unicode", db, "'a' LIKE 'a' ESCAPE 'é'", [], env1, fixed, none, tally)
  tally = run_fixed_free("not_like_escape_error", db, "'a' NOT LIKE 'a' ESCAPE 'xy'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_null_subject_bad_escape", db, "NULL LIKE 'a' ESCAPE 'xy'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_basic", db, "'abc' GLOB 'a*c'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_case_sensitive", db, "'abc' GLOB 'A*'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_question", db, "'abc' GLOB 'a?c'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_set_miss", db, "'abc' GLOB 'a[b]c'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_set_range", db, "'abc' GLOB 'a[b-d]c'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_set_invert", db, "'abc' GLOB 'a[^x]c'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_set_invert_miss", db, "'abc' GLOB 'a[^a]c'", [], env1, fixed, none, tally)
  tally = run_fixed_free("not_glob", db, "'abc' NOT GLOB 'd*'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_unmatched_set", db, "'a[b' GLOB 'a[b'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_number", db, "123 GLOB '12?'", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_blob", db, "X'6162' GLOB 'a?'", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_direct", db, "like('a%', 'abc')", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_direct_escape", db, "like('a%', 'abc', '!')", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_direct_escape_null", db, "like('a%', 'abc', NULL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_direct", db, "glob('a*', 'abc')", [], env1, fixed, none, tally)
  tally = run_fixed_free("like_direct_escape_error", db, "like('a%', 'abc', 'xy')", [], env1, fixed, none, tally)
  tally = run_fixed_free("glob_wrong_args", db, "glob('a*')", [], env1, fixed, none, tally)
  tally = run_fixed_free("regexp_operator", db, "'a' regexp 'b'", [], env1, fixed, none, tally)
  tally = run_fixed_free("regexp_direct", db, "regexp('a', 'b')", [], env1, fixed, none, tally)
  tally = run_fixed_free("match_operator", db, "'a' match 'b'", [], env1, fixed, none, tally)
  tally = run_fixed_free("match_direct", db, "match('a', 'b')", [], env1, fixed, none, tally)

  tally = run_fixed_free("case_skip_else", db, "CASE WHEN 1 THEN 5 ELSE abs(-9223372036854775808) END", [], env1, fixed, none, tally)
  tally = run_fixed_free("case_skip_then", db, "CASE WHEN 0 THEN abs(-9223372036854775808) ELSE 5 END", [], env1, fixed, none, tally)
  tally = run_fixed_free("case_no_else", db, "CASE WHEN 0 THEN abs(-9223372036854775808) END", [], env1, fixed, none, tally)
  tally = run_fixed_free("case_second_when", db, "CASE WHEN NULL THEN 1 WHEN 1 THEN 2 ELSE 3 END", [], env1, fixed, none, tally)
  tally = run_fixed_free("case_all_false", db, "CASE WHEN 0 THEN 1 WHEN 0 THEN 2 END", [], env1, fixed, none, tally)
  tally = run_fixed_free("case_simple", db, "CASE 1 WHEN 2 THEN 1 WHEN 1 THEN 7 ELSE 3 END", [], env1, fixed, none, tally)
  tally = run_fixed_free("case_affinity_text_when", db, "CASE '2' WHEN 2 THEN 1 ELSE 0 END", [], env1, fixed, none, tally)
  tally = run_fixed_free("case_collation_subject", db, "CASE 'A' COLLATE NOCASE WHEN 'a' THEN 1 ELSE 0 END", [], env1, fixed, none, tally)
  tally = run_fixed_free("case_collation_when", db, "CASE 'A' WHEN 'a' COLLATE NOCASE THEN 1 ELSE 0 END", [], env1, fixed, none, tally)
  tally = run_fixed_free("case_collation_skipped_branch", db, "(CASE WHEN 1 THEN 'a' ELSE 'b' COLLATE NOCASE END) = 'A'", [], env1, fixed, none, tally)
  tally = run_fixed_free("coalesce_skip", db, "coalesce(1, abs(-9223372036854775808))", [], env1, fixed, none, tally)
  tally = run_fixed_free("coalesce_error", db, "coalesce(NULL, abs(-9223372036854775808))", [], env1, fixed, none, tally)
  tally = run_fixed_free("coalesce_third", db, "coalesce(NULL, NULL, 5)", [], env1, fixed, none, tally)
  tally = run_fixed_free("coalesce_wrong_args", db, "coalesce(1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("ifnull_skip", db, "ifnull(1, abs(-9223372036854775808))", [], env1, fixed, none, tally)
  tally = run_fixed_free("ifnull_error", db, "ifnull(NULL, abs(-9223372036854775808))", [], env1, fixed, none, tally)
  tally = run_fixed_free("ifnull_one_arg", db, "ifnull(1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("ifnull_three_args", db, "ifnull(1, 2, 3)", [], env1, fixed, none, tally)
  tally = run_fixed_free("iif_skip_else", db, "iif(1, 5, abs(-9223372036854775808))", [], env1, fixed, none, tally)
  tally = run_fixed_free("iif_skip_then", db, "iif(0, abs(-9223372036854775808), 5)", [], env1, fixed, none, tally)
  tally = run_fixed_free("iif_pairs_four", db, "iif(0, 2, 3, 4)", [], env1, fixed, none, tally)
  tally = run_fixed_free("iif_pairs_four_null", db, "iif(0, 0, 0, 4)", [], env1, fixed, none, tally)
  tally = run_fixed_free("iif_odd_else", db, "iif(0, 1, 0, 2, 9)", [], env1, fixed, none, tally)
  tally = run_fixed_free("iif_even_no_else", db, "iif(0, 1, 0, 2, 0, 3)", [], env1, fixed, none, tally)
  tally = run_fixed_free("if_alias", db, "if(0, 1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("iif_one_arg", db, "iif(1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("if_one_arg", db, "if(1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("iif_skips_second_pair", db, "iif(1, 5, abs(-9223372036854775808), 7)", [], env1, fixed, none, tally)
  tally = run_fixed_free("coalesce_explicit_skipped", db, "coalesce('A', 'b' COLLATE NOCASE) = 'a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("iif_explicit_skipped", db, "iif(1, 'A', 'b' COLLATE NOCASE) = 'a'", [], env1, fixed, none, tally)

  tally = run_fixed_free("and_skip_zero", db, "0 AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("or_skip_one", db, "1 OR abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("or_skip_two", db, "2 OR abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_skip_right_zero", db, "abs(-9223372036854775808) AND 0", [], env1, fixed, none, tally)
  tally = run_fixed_free("or_skip_right_true", db, "abs(-9223372036854775808) OR TRUE", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_skip_right_false", db, "abs(-9223372036854775808) AND FALSE", [], env1, fixed, none, tally)
  tally = run_fixed_free("or_skip_right_one", db, "abs(-9223372036854775808) OR 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_eager_error", db, "1 AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("or_eager_error", db, "0 OR abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_always_true_left_error", db, "2 AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_chain", db, "0 AND 0 AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_chain_words", db, "TRUE AND FALSE AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_isnull_literal", db, "'a' IS NULL AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_isnull_null_error", db, "NULL IS NULL AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_isnull_true_error", db, "TRUE IS NULL AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_basic", db, "1 AND 2", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_text_false", db, "2 AND 'abc'", [], env1, fixed, none, tally)
  tally = run_fixed_free("or_basic", db, "0 OR 5", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_null_zero", db, "NULL AND 0", [], env1, fixed, none, tally)
  tally = run_fixed_free("or_null_one", db, "NULL OR 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("and_null_one", db, "NULL AND 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("or_null_zero", db, "NULL OR 0", [], env1, fixed, none, tally)

  tally = run_fixed_free("between_true", db, "1 BETWEEN 1 AND 2", [], env1, fixed, none, tally)
  tally = run_fixed_free("between_false", db, "0 BETWEEN 1 AND 2", [], env1, fixed, none, tally)
  tally = run_fixed_free("not_between", db, "3 NOT BETWEEN 1 AND 2", [], env1, fixed, none, tally)
  tally = run_fixed_free("between_null", db, "NULL BETWEEN 1 AND 2", [], env1, fixed, none, tally)
  tally = run_fixed_free("between_null_low", db, "1 BETWEEN NULL AND 2", [], env1, fixed, none, tally)
  tally = run_fixed_free("between_null_high", db, "2 BETWEEN 1 AND NULL", [], env1, fixed, none, tally)
  tally = run_fixed_free("not_between_eager", db, "0 NOT BETWEEN 1 AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("between_eager_low", db, "2 BETWEEN abs(-9223372036854775808) AND 3", [], env1, fixed, none, tally)
  tally = run_fixed_free("between_eager_high", db, "1 BETWEEN 1 AND abs(-9223372036854775808)", [], env1, fixed, none, tally)
  tally = run_fixed_free("between_coll_subject", db, "'A' COLLATE NOCASE BETWEEN 'a' AND 'a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("between_coll_high", db, "'A' BETWEEN 'a' AND 'a' COLLATE NOCASE", [], env1, fixed, none, tally)

  tally = run_fixed_free("in_true", db, "1 IN (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("not_in_true", db, "3 NOT IN (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_empty", db, "1 IN ()", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_empty_null", db, "NULL IN ()", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_empty_null_neg", db, "NULL NOT IN ()", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_null_then_match", db, "1 IN (NULL, 1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_null_no_match", db, "2 IN (NULL, 1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_neg_null_match", db, "1 NOT IN (1, NULL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_neg_null_nomatch", db, "1 NOT IN (2, NULL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_short_circuit", db, "1 IN (1, abs(-9223372036854775808))", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_eager_error", db, "1 IN (abs(-9223372036854775808))", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_empty_skips_subject", db, "abs(-9223372036854775808) IN ()", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_null_subject_error", db, "NULL IN (abs(-9223372036854775808))", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_coll_subject", db, "'a' COLLATE NOCASE IN ('A')", [], env1, fixed, none, tally)
  tally = run_fixed_free("in_coll_element_ignored", db, "'a' IN ('A' COLLATE NOCASE)", [], env1, fixed, none, tally)

  tally = run_fixed_free("row_eq", db, "(1, 2) = (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_neq", db, "(1, 2) <> (1, 3)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_eq_null", db, "(1, NULL) = (1, NULL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_eq_false_dominates", db, "(1, NULL) = (2, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_neq_false_dominates", db, "(1, NULL) <> (2, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_neq_null", db, "(1, NULL) <> (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_lt_null_second", db, "(1, NULL) < (2, 1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_gt_first_decides", db, "(2, 1) > (1, NULL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_le_null", db, "(1, NULL) <= (1, NULL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_lt_null", db, "(1, NULL) < (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_lt_second", db, "(1, 2) < (1, 3)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_ge_equal", db, "(1, 2) >= (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_ge_false", db, "(1, 1) >= (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_is", db, "(1, 2) IS (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_is_not", db, "(1, 2) IS NOT (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_is_null", db, "(1, NULL) IS (1, NULL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_is_null_not", db, "(1, NULL) IS (1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_in_list", db, "(1, 2) IN ((1, 2), (3, 4))", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_in_list_null", db, "(1, NULL) IN ((1, 2), (1, NULL))", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_in_list_null_no_match", db, "(1, 3) IN ((1, 2), (1, NULL))", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_in_empty", db, "(1, 2) IN ()", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_not_in", db, "(1, 2) NOT IN ((1, 2))", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_between", db, "(1, 2) BETWEEN (1, 1) AND (1, 3)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_between_null", db, "(1, NULL) BETWEEN (1, NULL) AND (2, 0)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_misuse_eq_scalar", db, "(1, 2) = 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_misuse_width", db, "(1, 2) = (1, 2, 3)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_misuse_standalone", db, "(1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_misuse_cast", db, "CAST((1, 2) AS TEXT)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_misuse_function", db, "length((1, 2))", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_in_terms_three", db, "(1, 2) IN ((1, 2, 3))", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_in_terms_one", db, "(1, 2) IN (1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_in_scalar_against_row", db, "1 IN ((1, 2))", [], env1, fixed, none, tally)
  tally = run_fixed_free("row_is_scalar", db, "(1, 2) IS 1", [], env1, fixed, none, tally)

  tally = run_fixed_free("unary_neg_text", db, "-'abc'", [], env1, fixed, none, tally)
  tally = run_fixed_free("unary_neg_numeric_text", db, "-'2'", [], env1, fixed, none, tally)
  tally = run_fixed_free("unary_neg_blob", db, "-X'32'", [], env1, fixed, none, tally)
  tally = run_fixed_free("unary_plus_text", db, "+'abc'", [], env1, fixed, none, tally)
  tally = run_fixed_free("unary_bitnot", db, "~0", [], env1, fixed, none, tally)
  tally = run_fixed_free("unary_not_zero", db, "NOT 0", [], env1, fixed, none, tally)
  tally = run_fixed_free("unary_not_null", db, "NOT NULL", [], env1, fixed, none, tally)
  tally = run_fixed_free("unary_not_text", db, "NOT 'abc'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_shift", db, "1 << 2", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_rshift_neg", db, "-1 >> 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_concat", db, "1 || 2.5", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_rem", db, "5 % 2", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_rem_real", db, "5.5 % 2", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_div_zero", db, "1 / 0", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_div_zero_real", db, "1.0 / 0", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_div_neg", db, "1 / -1", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_overflow_add", db, "9223372036854775807 + 1", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_overflow_div", db, "-9223372036854775808 / -1", [], env1, fixed, none, tally)
  tally = run_fixed_free("arith_overflow_abs", db, "abs(-9223372036854775808)", [], env1, fixed, none, tally)

  tally = run_fixed_free("func_abs_text", db, "abs('abc')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_abs_text_num", db, "abs('-3')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_abs_int", db, "abs(-3)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_abs_real", db, "abs(-3.5)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_abs_blob", db, "abs(X'32')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_abs_null", db, "abs(NULL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_length_text", db, "length('abc')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_length_int", db, "length(123)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_length_blob", db, "length(X'0001')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_length_text_nul", db, "length(CAST(X'00' AS TEXT))", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_typeof_real", db, "typeof(1.5)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_typeof_blob", db, "typeof(X'61')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_upper_int", db, "upper(123)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_upper_blob", db, "upper(X'6162')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_upper_text_nul", db, "upper(CAST(X'610062' AS TEXT))", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_lower_mixed", db, "lower('AbC')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_nullif_nocase", db, "nullif('A' COLLATE NOCASE, 'a')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_nullif_different", db, "nullif(1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_min_values", db, "min(1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_max_values", db, "max(1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_min_null", db, "min(NULL, 1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_max_null", db, "max(1, NULL)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_min_text_order", db, "min('a', 1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_min_tie", db, "min(1, 1.0)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_max_tie", db, "max(1, 1.0)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_min_tie_second", db, "min(1.0, 1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_max_tie_second", db, "max(1.0, 1)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_min_collation", db, "min('a' COLLATE NOCASE, 'B')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_max_collation", db, "max('a' COLLATE NOCASE, 'B')", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_min_three", db, "min(3, 1, 2)", [], env1, fixed, none, tally)
  tally = run_fixed_free("func_max_three", db, "max(3, 1, 2)", [], env1, fixed, none, tally)

  tally = run_fixed_free("arrow_attr", db, "'{\"a\":1}' -> '$.a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_sql", db, "'{\"a\":1}' ->> '$.a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_nested_sql", db, "'{\"a\":{\"b\":\"x\"}}' ->> '$.a.b'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_nested_json", db, "'{\"a\":{\"b\":\"x\"}}' -> '$.a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_array", db, "'[1,2,3]' ->> '$[0]'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_string", db, "'{\"a\":\"Abc\"}' ->> '$.a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_missing", db, "'{\"a\":1}' -> '$.b'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_null", db, "NULL -> '$.a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_malformed", db, "'{bad' -> '$.a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_malformed_text", db, "'not json' ->> '$.a'", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_skipped_dead", db, "CASE WHEN 1 THEN '{\"a\":1}' ->> '$.a' ELSE '{bad' ->> '$.a' END", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_executed_error", db, "CASE WHEN 0 THEN '{\"a\":1}' ->> '$.a' ELSE '{bad' ->> '$.a' END", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_coalesce_skip", db, "coalesce('{\"a\":1}' ->> '$.a', '{bad' ->> '$.a')", [], env1, fixed, none, tally)
  tally = run_fixed_free("arrow_iif_skip", db, "iif(0, '{bad' ->> '$.a', 5)", [], env1, fixed, none, tally)
  tally = run_fixed_table_row("arrow_table_attr", db, "c_json -> '$.a'", 1, env1, fixed, none, tally)
  tally = run_fixed_table_row("arrow_table_sql", db, "c_json ->> '$.a'", 1, env1, fixed, none, tally)
  tally = run_fixed_table_row("arrow_table_nested_sql", db, "c_json ->> '$.a.b'", 2, env2, fixed, none, tally)
  tally = run_fixed_table_row("arrow_table_nested_json", db, "c_json -> '$.a.b'", 2, env2, fixed, none, tally)

  let nested = nested_scope_env()
  tally = run_fixed_full("scope_inner_shadow", db, "a", "SELECT (SELECT a FROM (SELECT 1 AS a) i1) FROM (SELECT 'outer' AS a) o1", [], nested, fixed, none, tally)
  tally = run_fixed_full("scope_inner_affinity", db, "a = '1'", "SELECT (SELECT a = '1' FROM (SELECT CAST(1 AS NUMERIC) AS a) i1) FROM (SELECT 'outer' AS a) o1", [], nested, fixed, none, tally)
  tally = run_fixed_full("scope_outer_column", db, "b", "SELECT (SELECT b FROM (SELECT 1 AS a) i1) FROM (SELECT 'outer' AS a, 'outerb' AS b) o1", [], nested, fixed, none, tally)
  tally = run_fixed_full("scope_outer_qualified", db, "o1.a", "SELECT (SELECT o1.a FROM (SELECT 1 AS a) i1) FROM (SELECT 'outer' AS a) o1", [], nested, fixed, none, tally)
  tally = run_fixed_full("scope_inner_qualified", db, "i1.a", "SELECT (SELECT i1.a FROM (SELECT 1 AS a) i1) FROM (SELECT 'outer' AS a) o1", [], nested, fixed, none, tally)
  tally = expect_named_error("scope_no_column_anywhere", "no such column: c", "c", nested, fixed, none, tally)

  tally = run_fixed_free("param_add", db, "?1 + ?2", [7, "Ab"], env1, fixed, none, tally)
  tally = run_fixed_free("param_types", db, "typeof(?1) || typeof(?2)", [7, "Ab"], env1, fixed, none, tally)
  tally = run_fixed_free("raise_outside_trigger", db, "RAISE(ABORT, 'boom')", [], env1, fixed, none, tally)

  tally = run_fixed_full("exists_true", db, "EXISTS(SELECT 1)", "SELECT EXISTS(SELECT 1)", [], env1, fixed, runner_exists_checked, tally)
  tally = run_fixed_full("exists_false", db, "EXISTS(SELECT 1 WHERE 0)", "SELECT EXISTS(SELECT 1 WHERE 0)", [], env1, fixed, runner_empty, tally)
  tally = run_fixed_full("scalar_checked", db, "(SELECT 41)", "SELECT (SELECT 41)", [], env1, fixed, runner_scalar_checked, tally)
  tally = run_fixed_full("scalar_checked_add", db, "(SELECT 41) + 1", "SELECT (SELECT 41) + 1", [], env1, fixed, runner_scalar_checked, tally)
  tally = run_fixed_full("scalar_empty", db, "(SELECT 1 WHERE 0)", "SELECT (SELECT 1 WHERE 0)", [], env1, fixed, runner_empty, tally)
  tally = run_fixed_full("scalar_multi_col", db, "(SELECT 1, 2)", "SELECT (SELECT 1, 2)", [], env1, fixed, runner_scalar_pair, tally)
  tally = run_fixed_full("in_select_match", db, "'a' IN (SELECT x FROM u)", "SELECT 'a' IN (SELECT 'a' UNION ALL SELECT 'b' UNION ALL SELECT NULL)", [], env1, fixed, runner_in_rows, tally)
  tally = run_fixed_full("in_select_null", db, "'c' IN (SELECT x FROM u)", "SELECT 'c' IN (SELECT 'a' UNION ALL SELECT 'b' UNION ALL SELECT NULL)", [], env1, fixed, runner_in_rows, tally)
  tally = run_fixed_full("in_select_empty", db, "1 IN (SELECT 1 WHERE 0)", "SELECT 1 IN (SELECT 1 WHERE 0)", [], env1, fixed, runner_empty, tally)
  tally = run_fixed_full("in_table_one", db, "2 IN u", "SELECT 2 IN u", [], env1, fixed, runner_table_one, tally)
  tally = run_fixed_full("in_table_pair", db, "2 IN v", "SELECT 2 IN v", [], env1, fixed, runner_table_pair, tally)
  tally = run_fixed_full("in_row_select", db, "(1, 2) IN (SELECT 1, 2)", "SELECT (1, 2) IN (SELECT 1, 2)", [], env1, fixed, runner_row_pair, tally)
  tally = expect_named_error("runner_error", "runner failed", "EXISTS(SELECT 1)", env1, fixed, runner_error, tally)

  tally
}

proc negative_control() -> Tally {
  let fake: Result[relation.Operand, failure.DbError] = Ok(relation.Operand(value: value.SqlInt(1), affinity: value.NoAffinity, collation: null, explicit: false, json: false))
  compare_outcome("negative_control", "SELECT 2", fake, true, value.SqlInt(2), "", make_tally())
}

proc main() {
  let db = sqlite.memory()?
  let version_query = db.query("SELECT sqlite_version()", [])?
  let sqlite_version = cell_string(version_query.rows[0][0])
  print f"sqlite_version={sqlite_version}"
  assert sqlite_version == "3.54.1", "SQLite 3.54.1 is the expression oracle"
  let _ = db.execute("CREATE TABLE t(c_text TEXT, c_num NUMERIC, c_int INTEGER, c_real REAL, c_blob BLOB, c_none, c_nocase TEXT COLLATE NOCASE, c_rtrim TEXT COLLATE RTRIM, c_json TEXT)", [])?
  let insert_sql = "INSERT INTO t VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
  let p1: List[Bind] = ["1", 1, 1, 1.0, bytes.from_ints([97, 98]) ?? b"", 1, "Abc", "a  ", "{\"a\":1}"]
  let _ = db.execute(insert_sql, p1)?
  let p2: List[Bind] = ["abc", 2.5, -2, -0.5, bytes.from_ints([49]) ?? b"", "1", "abc", "a", "{\"a\":{\"b\":\"x\"}}"]
  let _ = db.execute(insert_sql, p2)?
  let p3: List[Bind] = ["A", "3", 7, 2.5, bytes.from_text(""), 2.5, "A", "A", "[1,2,3]"]
  let _ = db.execute(insert_sql, p3)?
  let p4: List[Bind] = ["a ", "abc", 0, 0.0, bytes.from_ints([0]) ?? b"", null, "a ", "", "{\"a\":\"Abc\"}"]
  let _ = db.execute(insert_sql, p4)?
  let p5: List[Bind] = [null, null, null, null, null, bytes.from_ints([65]) ?? b"", null, null, null]
  let _ = db.execute(insert_sql, p5)?
  let p6: List[Bind] = ["1.5", "0", 3, 3.0, bytes.from_ints([65]) ?? b"", "abc", "1", "1 ", "\"str\""]
  let _ = db.execute(insert_sql, p6)?
  let _ = db.execute("CREATE TABLE u(x INTEGER)", [])?
  let _ = db.execute("INSERT INTO u VALUES (2)", [])?
  let _ = db.execute("CREATE TABLE v(a, b)", [])?
  let stored_rows = db.query("SELECT c_text, c_num, c_int, c_real, c_blob, c_none, c_nocase, c_rtrim, c_json FROM t ORDER BY rowid", [])?
  var envs: List[relation.Env] = []
  var row_index = 0
  while row_index < stored_rows.rows.len() {
    let sql_row = stored_rows.rows[row_index]
    var values: List[value.Value] = []
    var column = 0
    while column < sql_row.len() {
      values += [cell_to_value(sql_row[column])]
      column += 1
    }
    envs += [make_env(values, row_index + 1, [value.SqlInt(7), text("Ab")])]
    row_index += 1
  }
  if envs.len() < 6 {
    print "SETUP FAILED: expected six rows"
    exit 1
  }
  let env1 = envs[0]
  let env2 = envs[1]
  var tally = make_tally()
  tally = run_fixed_cases(db, env1, env2, tally)
  var seed = 20261018
  var case_index = 0
  while case_index < 6000 {
    let depth_draw = draw_below(seed, 10)
    seed = depth_draw.state
    let depth = if depth_draw.value < 6 { 2 } else if depth_draw.value < 9 { 3 } else { 4 }
    let generated = gen_expr(seed, depth)
    seed = generated.state
    let row_draw = draw_below(seed, envs.len())
    seed = row_draw.state
    tally = run_random_case(db, case_index, generated.sql, row_draw.value, envs, tally)
    case_index += 1
  }
  let negative = negative_control()
  print f"negative_control: comparisons={negative.comparisons} mismatches={negative.mismatches}"
  print f"random_cases={tally.random_cases} fixed_cases={tally.fixed_cases}"
  print f"comparisons={tally.comparisons} mismatches={tally.mismatches}"
  if negative.comparisons == 0 or negative.mismatches == 0 {
    print "NEGATIVE CONTROL FAILED"
    exit 1
  }
  db.close()?
  if tally.random_cases < 5000 {
    print "EXPR REFERENCE FAILED: fewer than 5000 random expressions"
    exit 1
  }
  if tally.comparisons == 0 {
    print "EXPR REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if tally.mismatches > 0 {
    print "EXPR REFERENCE FAILED"
    exit 1
  }
  print "EXPR REFERENCE PASSED"
  exit 0
}
