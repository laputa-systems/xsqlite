##! Lean SQLite record decoder for hot tree and query row paths. It produces the
##! same values and Corrupt messages as storage.codec.record.decode while inlining
##! varint scanning and signed integer bodies to avoid per-field call overhead.
##! decode_prefix validates the whole record like decode but materializes only the
##! leading prefix columns, so index comparisons never build trailing values.
##! Row decoders share one planned core: row_plan builds a per-column plan once per
##! scan and decode_row_plan walks each record with that plan, skipping flag lookups
##! and conversion branches per column; decode_row_mapped and decode_row_selected
##! build the plan once per call for single-record decodes.

use src.contracts.failure
use src.contracts.value

const SERIAL_WIDTHS: List[Int] = [0, 1, 2, 3, 4, 6, 8]

pure read_signed_be(data: Bytes, at: Int, width: Int) -> Int {
  let hi = data.byte_at(at) ?? 0
  if width == 2 {
    let lo = data.byte_at(at + 1) ?? 0
    let v = hi * 256 + lo
    if hi >= 128 { return v - 65536 }
    return v
  }
  if width == 4 {
    let b1 = data.byte_at(at + 1) ?? 0
    let b2 = data.byte_at(at + 2) ?? 0
    let b3 = data.byte_at(at + 3) ?? 0
    let v = hi * 16777216 + b1 * 65536 + b2 * 256 + b3
    if hi >= 128 { return v - 4294967296 }
    return v
  }
  if width == 1 {
    if hi >= 128 { return hi - 256 }
    return hi
  }
  if width == 8 {
    match bytes.unpack_signed(data, at, 8, "big") {
      Ok(number) => { return number },
      Err(_) => { return 0 },
    }
  }
  var v = hi
  var k = 1
  while k < width {
    v = v.word_shl(8).word_or(data.byte_at(at + k) ?? 0)
    k += 1
  }
  if hi.word_and(128) != 0 { v = v.word_or((0 - 1).word_shl(width * 8)) }
  v
}

pure read_record_header(data: Bytes, total: Int) -> Result[Int, failure.DbError] {
  let first_header = data.byte_at(0) ?? 0
  if first_header < 128 { return Ok(first_header) }
  if total > 1 {
    let second = data.byte_at(1) ?? 128
    if second < 128 { return Ok(first_header.word_and(127).word_shl(7).word_or(second)) }
  }
  var header_value = 0
  var i = 0
  while i < 9 {
    if i >= total { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
    let byte = data.byte_at(i) ?? 0
    if i == 8 {
      return Ok(header_value.word_shl(8).word_or(byte))
    }
    header_value = header_value.word_shl(7).word_or(byte.word_and(127))
    if byte.word_and(128) == 0 { return Ok(header_value) }
    i += 1
  }
  Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
}

## Decodes one complete SQLite record into values, reading a stored NaN as NULL.
export pure decode(data: Bytes) -> Result[List[value.Value], failure.DbError] {
  decode_prefix(data, data.len())
}

## Builds the per-column decode plan for decode_row_plan: 0 skipped, 1 stored value, 2 REAL-mapped stored value, 3 rowid alias, 4 NULL placeholder.
export pure row_plan(alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int) -> List[Int] {
  var plan: List[Int] = []
  var column = 0
  while column < width {
    if column >= needed_flags.len() or !needed_flags[column] {
      plan += [0]
    } else if column == alias {
      plan += [3]
    } else if column < real_flags.len() and real_flags[column] {
      plan += [2]
    } else {
      plan += [1]
    }
    column += 1
  }
  plan
}

pure mapped_plan(alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int) -> List[Int] {
  var plan: List[Int] = []
  var column = 0
  while column < width {
    if column >= needed_flags.len() or !needed_flags[column] {
      plan += [4]
    } else if column == alias {
      plan += [3]
    } else if column < real_flags.len() and real_flags[column] {
      plan += [2]
    } else {
      plan += [1]
    }
    column += 1
  }
  plan
}

## Result of decoding selected columns: values in column order and whether the record had fewer columns than width.
export type SelectedRow = {values: List[value.Value], short: Bool}

## Decodes a rowid-table record through a precomputed plan from row_plan, returning the materialized values in column order plus the hidden rowid when include_rowid and want_rowid are set. It validates every column header, serial type and body extent exactly like decode and reports short records so the caller can apply column defaults.
export pure decode_row_plan(data: Bytes, plan: List[Int], width: Int, rowid: Int, include_rowid: Bool, want_rowid: Bool) -> Result[SelectedRow, failure.DbError] {
  let total = data.len()
  if total < 1 {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
  }
  let first_header = data.byte_at(0) ?? 0
  let header_size = read_record_header(data, total)?
  var cursor = 1
  if first_header >= 128 {
    var scan = 1
    while scan < 8 and (data.byte_at(scan) ?? 0) >= 128 { scan += 1 }
    cursor = scan + 1
  }
  if header_size < cursor or header_size > total {
    return Err(failure.DbError.Corrupt(page: 0, message: "invalid record header size"))
  }
  var body_cursor = header_size
  var values: List[value.Value] = []
  var column = 0
  while cursor < header_size {
    let first_serial = data.byte_at(cursor) ?? 0
    var serial = 0
    if first_serial < 128 {
      serial = first_serial
      cursor += 1
    } else {
      var serial_value = 0
      var j = 0
      var done = false
      while j < 9 and !done {
        let pos = cursor + j
        if pos >= header_size { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
        let byte = data.byte_at(pos) ?? 0
        if j == 8 {
          serial_value = serial_value.word_shl(8).word_or(byte)
          cursor = pos + 1
          done = true
        } else {
          serial_value = serial_value.word_shl(7).word_or(byte.word_and(127))
          if byte.word_and(128) == 0 {
            cursor = pos + 1
            done = true
          }
        }
        j += 1
      }
      if !done { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
      serial = serial_value
    }
    let kind = if column < width { plan[column] } else { 0 }
    if kind == 1 or kind == 2 {
      if serial >= 1 and serial <= 6 {
        let w = SERIAL_WIDTHS[serial]
        if w > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        let number = read_signed_be(data, body_cursor, w)
        body_cursor += w
        if kind == 2 { values += [value.SqlReal(number.float())] } else { values += [value.SqlInt(number)] }
      } else if serial == 7 {
        if 8 > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        let parsed = match bytes.unpack_float(data, body_cursor, "binary64", "big") {
          Ok(number) => number,
          Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) },
        }
        body_cursor += 8
        if parsed != parsed { values += [value.SqlNull] } else { values += [value.SqlReal(parsed)] }
      } else if serial == 0 {
        values += [value.SqlNull]
      } else if serial == 8 {
        if kind == 2 { values += [value.SqlReal(0.0)] } else { values += [value.SqlInt(0)] }
      } else if serial == 9 {
        if kind == 2 { values += [value.SqlReal(1.0)] } else { values += [value.SqlInt(1)] }
      } else if serial >= 12 {
        let length = (serial - 12) / 2
        if length > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        let body = data[body_cursor..body_cursor + length]
        body_cursor += length
        if serial % 2 == 0 { values += [value.SqlBlob(body)] } else { values += [value.SqlText(body)] }
      } else if serial < 0 {
        return Err(failure.DbError.Corrupt(page: 0, message: "negative serial type"))
      } else {
        return Err(failure.DbError.Corrupt(page: 0, message: "reserved serial type"))
      }
    } else {
      if serial >= 1 and serial <= 6 {
        let w = SERIAL_WIDTHS[serial]
        if w > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        body_cursor += w
      } else if serial >= 12 {
        let length = (serial - 12) / 2
        if length > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        body_cursor += length
      } else if serial == 7 {
        if 8 > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        match bytes.unpack_float(data, body_cursor, "binary64", "big") {
          Ok(_) => {},
          Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) },
        }
        body_cursor += 8
      } else if serial < 0 {
        return Err(failure.DbError.Corrupt(page: 0, message: "negative serial type"))
      } else if serial == 10 or serial == 11 {
        return Err(failure.DbError.Corrupt(page: 0, message: "reserved serial type"))
      }
      if kind == 3 {
        values += [value.SqlInt(rowid)]
      } else if kind == 4 {
        values += [value.SqlNull]
      }
    }
    column += 1
  }
  if body_cursor != total {
    return Err(failure.DbError.Corrupt(page: 0, message: "record body length does not match header"))
  }
  if column < width {
    return Ok(SelectedRow(values: [], short: true))
  }
  if want_rowid and include_rowid {
    values += [value.SqlInt(rowid)]
  }
  Ok(SelectedRow(values: values, short: false))
}

## Decodes a rowid-table record into only the columns selected by needed_flags, in
## column order, plus the hidden rowid when want_rowid and include_rowid are set. It
## validates every column header, serial type and body extent exactly like
## decode_row_mapped and reports short records so the caller can apply column defaults.
export pure decode_row_selected(data: Bytes, alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int, rowid: Int, include_rowid: Bool, want_rowid: Bool) -> Result[SelectedRow, failure.DbError] {
  decode_row_plan(data, row_plan(alias, real_flags, needed_flags, width), width, rowid, include_rowid, want_rowid)
}

## Decodes a complete record into a mapped rowid-table source row: every column position is present, the rowid alias takes rowid, REAL columns holding integers become REAL, unneeded columns become NULL placeholders, and a rowid table appends its hidden rowid column. Returns an empty list when the record has fewer columns than width so the caller can apply column defaults.
export pure decode_row_mapped(data: Bytes, alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int, rowid: Int, include_rowid: Bool) -> Result[List[value.Value], failure.DbError] {
  let decoded = decode_row_plan(data, mapped_plan(alias, real_flags, needed_flags, width), width, rowid, include_rowid, false)?
  if decoded.short { return Ok([]) }
  if include_rowid { return Ok(decoded.values + [value.SqlInt(rowid)]) }
  Ok(decoded.values)
}

## Decodes the leading prefix columns of one SQLite record, validating the whole
## header and body layout exactly like decode.
export pure decode_prefix(data: Bytes, prefix: Int) -> Result[List[value.Value], failure.DbError] {
  let total = data.len()
  if total < 1 {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
  }
  let first_header = data.byte_at(0) ?? 0
  let header_size = read_record_header(data, total)?
  var cursor = 1
  if first_header >= 128 {
    var scan = 1
    while scan < 8 and (data.byte_at(scan) ?? 0) >= 128 { scan += 1 }
    cursor = scan + 1
  }
  if header_size < cursor or header_size > total {
    return Err(failure.DbError.Corrupt(page: 0, message: "invalid record header size"))
  }
  var body_cursor = header_size
  var values: List[value.Value] = []
  var column = 0
  while cursor < header_size {
    let first_serial = data.byte_at(cursor) ?? 0
    var serial = 0
    if first_serial < 128 {
      serial = first_serial
      cursor += 1
    } else {
      var serial_value = 0
      var j = 0
      var done = false
      while j < 9 and !done {
        let pos = cursor + j
        if pos >= header_size {
          return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
        }
        let byte = data.byte_at(pos) ?? 0
        if j == 8 {
          serial_value = serial_value.word_shl(8).word_or(byte)
          cursor = pos + 1
          done = true
        } else {
          serial_value = serial_value.word_shl(7).word_or(byte.word_and(127))
          if byte.word_and(128) == 0 {
            cursor = pos + 1
            done = true
          }
        }
        j += 1
      }
      if !done {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
      }
      serial = serial_value
    }
    if serial < 0 {
      return Err(failure.DbError.Corrupt(page: 0, message: "negative serial type"))
    }
    if serial == 10 or serial == 11 {
      return Err(failure.DbError.Corrupt(page: 0, message: "reserved serial type"))
    }
    if column < prefix {
      if serial >= 1 and serial <= 6 {
        let w = SERIAL_WIDTHS[serial]
        if w > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        values += [value.SqlInt(read_signed_be(data, body_cursor, w))]
        body_cursor += w
      } else if serial == 7 {
        if 8 > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        match bytes.unpack_float(data, body_cursor, "binary64", "big") {
          Ok(number) => { values += [if number != number { value.SqlNull } else { value.SqlReal(number) }] },
          Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) },
        }
        body_cursor += 8
      } else if serial == 0 {
        values += [value.SqlNull]
      } else if serial == 8 {
        values += [value.SqlInt(0)]
      } else if serial == 9 {
        values += [value.SqlInt(1)]
      } else {
        let length = (serial - 12) / 2
        if length > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        let body = data[body_cursor..body_cursor + length]
        body_cursor += length
        if serial % 2 == 0 { values += [value.SqlBlob(body)] } else { values += [value.SqlText(body)] }
      }
    } else {
      if serial >= 1 and serial <= 6 {
        let w = SERIAL_WIDTHS[serial]
        if w > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        body_cursor += w
      } else if serial == 7 {
        if 8 > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        match bytes.unpack_float(data, body_cursor, "binary64", "big") {
          Ok(_) => {},
          Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) },
        }
        body_cursor += 8
      } else if serial == 0 or serial == 8 or serial == 9 {
      } else {
        let length = (serial - 12) / 2
        if length > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        body_cursor += length
      }
    }
    column += 1
  }
  if body_cursor != total {
    return Err(failure.DbError.Corrupt(page: 0, message: "record body length does not match header"))
  }
  Ok(values)
}
