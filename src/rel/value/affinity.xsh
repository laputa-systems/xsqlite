##! SQLite 3.54.1 affinity, STRICT type checks and CAST over src/contracts/value values.

use src.contracts.value
use src.contracts.failure
use src.rel.value.number

## A STRICT table column's standard declared type.
export enum StrictType { StrictInt, StrictInteger, StrictReal, StrictText, StrictBlob, StrictAny }

## Two operands after the comparison affinity SQLite applies to a binary comparison.
export type AffinePair = {left: value.Value, right: value.Value}

pure ascii_lower(byte: Int) -> Int {
  if byte >= 65 and byte <= 90 { byte + 32 } else { byte }
}

pure affinity_scan(declared: Bytes) -> value.Affinity {
  var h = 0
  var affinity = value.NumericAffinity
  var i = 0
  let n = declared.len()
  while i < n {
    let byte = declared.byte_at(i) ?? 0
    if byte == 0 { break }
    h = ((h.word_shl(8)).word_or(ascii_lower(byte))).word_and(4294967295)
    if h == 1667785074 {
      affinity = value.TextAffinity
    } else if h == 1668050786 {
      affinity = value.TextAffinity
    } else if h == 1952807028 {
      affinity = value.TextAffinity
    } else if h == 1651273570 and (affinity == value.NumericAffinity or affinity == value.RealAffinity) {
      affinity = value.BlobAffinity
    } else if h == 1919246700 and affinity == value.NumericAffinity {
      affinity = value.RealAffinity
    } else if h == 1718382433 and affinity == value.NumericAffinity {
      affinity = value.RealAffinity
    } else if h == 1685026146 and affinity == value.NumericAffinity {
      affinity = value.RealAffinity
    } else if h.word_and(16777215) == 6909556 {
      affinity = value.IntegerAffinity
      break
    }
    i += 1
  }
  affinity
}

## Derives a column affinity from a declared type by sqlite3AffinityType's substring rules. An empty declared type is BLOB affinity, as for a column with no type.
export pure affinity_from_declared_type(declared: Bytes) -> value.Affinity {
  if declared.len() == 0 { return value.BlobAffinity }
  affinity_scan(declared)
}

pure normalize_null(v: value.Value) -> value.Value {
  match v {
    value.SqlReal(r) => if number.real_is_nan(r) { value.SqlNull } else { v }
    else => v
  }
}

pure text_affinity(v: value.Value) -> value.Value {
  match v {
    value.SqlInt(number_value) => value.SqlText(number.integer_text(number_value))
    value.SqlReal(real_value) => number.real_to_text(real_value)
    else => v
  }
}

pure numeric_text_affinity(text: Bytes, try_int: Bool) -> value.Value {
  let scan = number.parse_real_text(text)
  if scan.code <= 0 { return value.SqlText(text) }
  if scan.code.word_and(2) == 0 {
    let candidate = number.real_to_integer(scan.value)
    if number.real_same_as_integer(scan.value, candidate) { return value.SqlInt(candidate) }
    let integer_scan = number.parse_integer_text(text)
    if integer_scan.code == 0 { return value.SqlInt(integer_scan.value) }
  }
  if try_int { return number.integer_affinity_real(scan.value) }
  value.SqlReal(scan.value)
}

pure numeric_bytes_value(data: Bytes) -> value.Value {
  let scan = number.parse_real_text(data)
  let integer_scan = number.parse_integer_text(data)
  if scan.code.word_and(2) == 0 and integer_scan.code < 2 {
    return value.SqlInt(integer_scan.value)
  }
  let candidate = number.real_to_integer(scan.value)
  if number.real_same_as_integer(scan.value, candidate) { return value.SqlInt(candidate) }
  value.SqlReal(scan.value)
}

## Applies an affinity to a value as a column or storage conversion does, including REAL affinity's conversion of Integer to Real.
export pure apply_for_storage(affinity: value.Affinity, input: value.Value) -> value.Value {
  let v = normalize_null(input)
  match affinity {
    value.NoAffinity => v
    value.BlobAffinity => v
    value.TextAffinity => text_affinity(v)
    value.NumericAffinity => match v {
      value.SqlText(data) => numeric_text_affinity(data, true)
      value.SqlReal(real_value) => number.integer_affinity_real(real_value)
      else => v
    }
    value.IntegerAffinity => match v {
      value.SqlText(data) => numeric_text_affinity(data, true)
      value.SqlReal(real_value) => number.integer_affinity_real(real_value)
      else => v
    }
    value.RealAffinity => {
      let numeric = match v {
        value.SqlText(data) => numeric_text_affinity(data, true)
        value.SqlReal(real_value) => number.integer_affinity_real(real_value)
        else => v
      }
      match numeric {
        value.SqlInt(integer) => value.SqlReal(integer.float())
        else => numeric
      }
    }
  }
}

## Applies an affinity to both operands of a comparison as SQLite's comparison opcodes do. Numeric, Integer and Real affinities convert well-formed text to numeric without forcing integers; Text affinity stringifies numeric operands only when the other side is text.
export pure comparison_pair(affinity: value.Affinity, left: value.Value, right: value.Value) -> AffinePair {
  let l = normalize_null(left)
  let r = normalize_null(right)
  match affinity {
    value.NumericAffinity => {
      let l2 = match l {
        value.SqlText(data) => numeric_text_affinity(data, false)
        else => l
      }
      let r2 = match r {
        value.SqlText(data) => numeric_text_affinity(data, false)
        else => r
      }
      AffinePair(left: l2, right: r2)
    }
    value.IntegerAffinity => {
      let l2 = match l {
        value.SqlText(data) => numeric_text_affinity(data, false)
        else => l
      }
      let r2 = match r {
        value.SqlText(data) => numeric_text_affinity(data, false)
        else => r
      }
      AffinePair(left: l2, right: r2)
    }
    value.RealAffinity => {
      let l2 = match l {
        value.SqlText(data) => numeric_text_affinity(data, false)
        else => l
      }
      let r2 = match r {
        value.SqlText(data) => numeric_text_affinity(data, false)
        else => r
      }
      AffinePair(left: l2, right: r2)
    }
    value.TextAffinity => {
      let has_text = match l { value.SqlText(_) => true, else => match r { value.SqlText(_) => true, else => false } }
      if !has_text { return AffinePair(left: l, right: r) }
      let l2 = match l {
        value.SqlText(_) => l
        value.SqlInt(_) => text_affinity(l)
        value.SqlReal(_) => text_affinity(l)
        else => l
      }
      let r2 = match r {
        value.SqlText(_) => r
        value.SqlInt(_) => text_affinity(r)
        value.SqlReal(_) => text_affinity(r)
        else => r
      }
      AffinePair(left: l2, right: r2)
    }
    else => AffinePair(left: l, right: r)
  }
}

## Parses a STRICT table declared type. Only INT, INTEGER, REAL, TEXT, BLOB and ANY are standard strict types.
export pure strict_type(declared: Bytes) -> Result[StrictType, failure.DbError] {
  let n = declared.len()
  var lower: List[Int] = []
  var i = 0
  while i < n {
    lower += [ascii_lower(declared.byte_at(i) ?? 0)]
    i += 1
  }
  let text = match bytes.from_ints(lower) {
    Ok(data) => data
    Err(_) => { return Err(failure.DbError.Unsupported(feature: "strict datatype", message: "declared type is not bytes")) }
  }
  if text == b"int" { return Ok(StrictInt) }
  if text == b"integer" { return Ok(StrictInteger) }
  if text == b"real" { return Ok(StrictReal) }
  if text == b"text" { return Ok(StrictText) }
  if text == b"blob" { return Ok(StrictBlob) }
  if text == b"any" { return Ok(StrictAny) }
  Err(failure.DbError.Unsupported(feature: "strict datatype", message: "unknown STRICT column datatype"))
}

pure value_type_name(v: value.Value) -> Str {
  match v {
    value.SqlNull => "NULL"
    value.SqlInt(_) => "INTEGER"
    value.SqlReal(_) => "REAL"
    value.SqlText(_) => "TEXT"
    value.SqlBlob(_) => "BLOB"
  }
}

pure strict_type_name(kind: StrictType) -> Str {
  match kind {
    StrictInt => "INT"
    StrictInteger => "INTEGER"
    StrictReal => "REAL"
    StrictText => "TEXT"
    StrictBlob => "BLOB"
    StrictAny => "ANY"
  }
}

## Applies a STRICT column's affinity and type check. NULL is accepted; a mismatch returns failure.DbError.Constraint with DatatypeConstraint.
export pure strict_check(declared: Bytes, input: value.Value) -> Result[value.Value, failure.DbError] {
  let kind = strict_type(declared)?
  let column_affinity = match kind {
    StrictInt => value.IntegerAffinity
    StrictInteger => value.IntegerAffinity
    StrictReal => value.RealAffinity
    StrictText => value.TextAffinity
    StrictBlob => value.BlobAffinity
    StrictAny => value.BlobAffinity
  }
  let converted = apply_for_storage(column_affinity, input)
  match converted {
    value.SqlNull => Ok(converted)
    else => {
      let accepted = match kind {
        StrictInt => match converted { value.SqlInt(_) => true, else => false }
        StrictInteger => match converted { value.SqlInt(_) => true, else => false }
        StrictReal => match converted { value.SqlReal(_) => true, else => false }
        StrictText => match converted { value.SqlText(_) => true, else => false }
        StrictBlob => match converted { value.SqlBlob(_) => true, else => false }
        StrictAny => true
      }
      if accepted { return Ok(converted) }
      let actual = value_type_name(converted)
      let expected = strict_type_name(kind)
      Err(failure.DbError.Constraint(kind: failure.DatatypeConstraint, message: f"cannot store {actual} value in {expected} column"))
    }
  }
}

## Applies CAST(v AS type) where the target is given as an affinity.
export pure cast_to_affinity(target: value.Affinity, input: value.Value) -> Result[value.Value, failure.DbError] {
  let v = normalize_null(input)
  match target {
    value.NoAffinity => Err(failure.DbError.Unsupported(feature: "cast", message: "CAST requires a target type"))
    value.BlobAffinity => match v {
      value.SqlNull => Ok(value.SqlNull)
      value.SqlBlob(data) => Ok(value.SqlBlob(data))
      else => match text_affinity(v) {
        value.SqlText(data) => Ok(value.SqlBlob(data))
        else => Ok(value.SqlNull)
      }
    }
    value.TextAffinity => match v {
      value.SqlNull => Ok(value.SqlNull)
      value.SqlText(data) => Ok(value.SqlText(data))
      value.SqlBlob(data) => Ok(value.SqlText(data))
      value.SqlInt(integer) => Ok(value.SqlText(number.integer_text(integer)))
      value.SqlReal(real_value) => Ok(number.real_to_text(real_value))
    }
    value.NumericAffinity => match v {
      value.SqlNull => Ok(value.SqlNull)
      value.SqlInt(_) => Ok(v)
      value.SqlReal(_) => Ok(v)
      value.SqlText(data) => Ok(numeric_bytes_value(data))
      value.SqlBlob(data) => Ok(numeric_bytes_value(data))
    }
    value.IntegerAffinity => match v {
      value.SqlNull => Ok(value.SqlNull)
      value.SqlInt(_) => Ok(v)
      value.SqlReal(real_value) => Ok(value.SqlInt(number.real_to_integer(real_value)))
      value.SqlText(data) => Ok(value.SqlInt(number.cast_text_to_integer(data)))
      value.SqlBlob(data) => Ok(value.SqlInt(number.cast_text_to_integer(data)))
    }
    value.RealAffinity => match v {
      value.SqlNull => Ok(value.SqlNull)
      value.SqlReal(_) => Ok(v)
      value.SqlInt(integer) => Ok(value.SqlReal(integer.float()))
      value.SqlText(data) => Ok(value.SqlReal(number.cast_text_to_real(data)))
      value.SqlBlob(data) => Ok(value.SqlReal(number.cast_text_to_real(data)))
    }
  }
}

## Applies CAST(v AS declared_type), choosing the target affinity by SQLite's declared-type substring rules.
export pure cast_value(input: value.Value, declared_type: Bytes) -> Result[value.Value, failure.DbError] {
  cast_to_affinity(affinity_scan(declared_type), input)
}
