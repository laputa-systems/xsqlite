##! Lean SQLite record decoder for hot tree and query row paths. It produces the
##! same values and Corrupt messages as storage.codec.record.decode while inlining
##! varint scanning and signed integer bodies to avoid per-field call overhead.
##! decode_prefix validates the whole record like decode but materializes only the
##! leading prefix columns, so index comparisons never build trailing values.

use src.contracts.failure
use src.contracts.value

## Decodes one complete SQLite record into values, reading a stored NaN as NULL.
export pure decode(data: Bytes) -> Result[List[value.Value], failure.DbError] {
  decode_prefix(data, data.len())
}


pure decode_signed_width(data: Bytes, at: Int, width: Int) -> Result[Int, failure.DbError] {
  if width == 1 or width == 2 or width == 4 or width == 8 {
    match bytes.unpack_signed(data, at, width, "big") {
      Ok(number) => Ok(number),
      Err(_) => Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")),
    }
  } else {
    var ival = 0
    var k = 0
    var top = 0
    while k < width {
      let byte = data.byte_at(at + k) ?? 0
      if k == 0 { top = byte }
      ival = ival.word_shl(8).word_or(byte)
      k += 1
    }
    if top.word_and(128) != 0 {
      ival = ival.word_or((0 - 1).word_shl(width * 8))
    }
    Ok(ival)
  }
}

## Decodes a complete record into a mapped rowid-table source row: every column position is present, the rowid alias takes rowid, REAL columns holding integers become REAL, unneeded columns become NULL placeholders, and a rowid table appends its hidden rowid column. Returns an empty list when the record has fewer columns than width so the caller can apply column defaults.
export pure decode_row_mapped(data: Bytes, alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int, rowid: Int, include_rowid: Bool) -> Result[List[value.Value], failure.DbError] {
  let total = data.len()
  if total < 1 {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
  }
  let first_header = data.byte_at(0) ?? 0
  var header_size = 0
  var cursor = 0
  if first_header < 128 {
    header_size = first_header
    cursor = 1
  } else {
    var header_value = 0
    var parsed = false
    var i = 0
    while i < 9 and !parsed {
      if i >= total { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
      let byte = data.byte_at(i) ?? 0
      if i == 8 {
        header_value = header_value.word_shl(8).word_or(byte)
        cursor = i + 1
        parsed = true
      } else {
        header_value = header_value.word_shl(7).word_or(byte.word_and(127))
        if byte.word_and(128) == 0 {
          cursor = i + 1
          parsed = true
        }
      }
      i += 1
    }
    if !parsed { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
    header_size = header_value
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
      var serial_done = false
      var j = 0
      while j < 9 and !serial_done {
        let pos = cursor + j
        if pos >= header_size { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
        let byte = data.byte_at(pos) ?? 0
        if j == 8 {
          serial_value = serial_value.word_shl(8).word_or(byte)
          cursor = pos + 1
          serial_done = true
        } else {
          serial_value = serial_value.word_shl(7).word_or(byte.word_and(127))
          if byte.word_and(128) == 0 {
            cursor = pos + 1
            serial_done = true
          }
        }
        j += 1
      }
      if !serial_done { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
      serial = serial_value
    }
    if serial < 0 { return Err(failure.DbError.Corrupt(page: 0, message: "negative serial type")) }
    if serial == 10 or serial == 11 { return Err(failure.DbError.Corrupt(page: 0, message: "reserved serial type")) }
    let in_row = column < width
    let materialize = in_row and needed_flags[column]
    if serial == 0 {
      if in_row {
        if materialize and column == alias { values += [value.SqlInt(rowid)] } else { values += [value.SqlNull] }
      }
    } else if serial <= 6 {
      let int_width = if serial == 1 { 1 } else if serial == 2 { 2 } else if serial == 3 { 3 } else if serial == 4 { 4 } else if serial == 5 { 6 } else { 8 }
      if int_width > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
      if in_row {
        if !materialize {
          values += [value.SqlNull]
        } else if column == alias {
          values += [value.SqlInt(rowid)]
        } else {
          match decode_signed_width(data, body_cursor, int_width) {
            Ok(number) => {
              if real_flags[column] { values += [value.SqlReal(number.float())] } else { values += [value.SqlInt(number)] }
            },
            Err(error) => { return Err(error) },
          }
        }
      }
      body_cursor += int_width
    } else if serial == 7 {
      if 8 > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
      let parsed_float = match bytes.unpack_float(data, body_cursor, "binary64", "big") {
        Ok(number) => number,
        Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) },
      }
      if in_row {
        if !materialize {
          values += [value.SqlNull]
        } else if column == alias {
          values += [value.SqlInt(rowid)]
        } else if parsed_float != parsed_float {
          values += [value.SqlNull]
        } else {
          values += [value.SqlReal(parsed_float)]
        }
      }
      body_cursor += 8
    } else if serial == 8 or serial == 9 {
      if in_row {
        if !materialize {
          values += [value.SqlNull]
        } else if column == alias {
          values += [value.SqlInt(rowid)]
        } else if real_flags[column] {
          values += [value.SqlReal(if serial == 8 { 0.0 } else { 1.0 })]
        } else {
          values += [value.SqlInt(if serial == 8 { 0 } else { 1 })]
        }
      }
    } else {
      let is_blob = serial % 2 == 0
      let length = if is_blob { (serial - 12) / 2 } else { (serial - 13) / 2 }
      if length > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
      if in_row {
        if !materialize {
          values += [value.SqlNull]
        } else if column == alias {
          values += [value.SqlInt(rowid)]
        } else {
          let body = data[body_cursor..body_cursor + length]
          if is_blob { values += [value.SqlBlob(body)] } else { values += [value.SqlText(body)] }
        }
      }
      body_cursor += length
    }
    column += 1
  }
  if body_cursor != total {
    return Err(failure.DbError.Corrupt(page: 0, message: "record body length does not match header"))
  }
  if column < width {
    return Ok([])
  }
  if include_rowid {
    values += [value.SqlInt(rowid)]
  }
  Ok(values)
}

## Result of decoding selected columns: values in column order and whether the record had fewer columns than width.
export type SelectedRow = {values: List[value.Value], short: Bool}

## Decodes a rowid-table record into only the columns selected by needed_flags, in
## column order, plus the hidden rowid when want_rowid and include_rowid are set. It
## validates every column header, serial type and body extent exactly like
## decode_row_mapped and reports short records so the caller can apply column defaults.
export pure decode_row_selected(data: Bytes, alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int, rowid: Int, include_rowid: Bool, want_rowid: Bool) -> Result[SelectedRow, failure.DbError] {
  let total = data.len()
  if total < 1 {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
  }
  let first_header = data.byte_at(0) ?? 0
  var header_size = 0
  var cursor = 0
  if first_header < 128 {
    header_size = first_header
    cursor = 1
  } else {
    var header_value = 0
    var parsed = false
    var i = 0
    while i < 9 and !parsed {
      if i >= total { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
      let byte = data.byte_at(i) ?? 0
      if i == 8 {
        header_value = header_value.word_shl(8).word_or(byte)
        cursor = i + 1
        parsed = true
      } else {
        header_value = header_value.word_shl(7).word_or(byte.word_and(127))
        if byte.word_and(128) == 0 {
          cursor = i + 1
          parsed = true
        }
      }
      i += 1
    }
    if !parsed { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
    header_size = header_value
  }
  if header_size < cursor or header_size > total {
    return Err(failure.DbError.Corrupt(page: 0, message: "invalid record header size"))
  }
  var body_cursor = header_size
  var values: List[value.Value] = []
  var column = 0
  while cursor < header_size and column < width {
    let first_serial = data.byte_at(cursor) ?? 0
    var serial = 0
    if first_serial < 128 {
      serial = first_serial
      cursor += 1
    } else {
      var serial_value = 0
      var serial_done = false
      var j = 0
      while j < 9 and !serial_done {
        let pos = cursor + j
        if pos >= header_size { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
        let byte = data.byte_at(pos) ?? 0
        if j == 8 {
          serial_value = serial_value.word_shl(8).word_or(byte)
          cursor = pos + 1
          serial_done = true
        } else {
          serial_value = serial_value.word_shl(7).word_or(byte.word_and(127))
          if byte.word_and(128) == 0 {
            cursor = pos + 1
            serial_done = true
          }
        }
        j += 1
      }
      if !serial_done { return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint")) }
      serial = serial_value
    }
    let materialize = needed_flags[column]
    if !materialize {
      if serial >= 0 and serial <= 6 {
        if serial != 0 {
          let int_width = if serial <= 4 { serial } else if serial == 5 { 6 } else { 8 }
          if int_width > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
          body_cursor += int_width
        }
      } else if serial == 7 {
        if 8 > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        body_cursor += 8
      } else if serial == 8 or serial == 9 {
      } else if serial >= 12 {
        let is_blob = serial % 2 == 0
        let length = if is_blob { (serial - 12) / 2 } else { (serial - 13) / 2 }
        if length > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        body_cursor += length
      } else if serial < 0 {
        return Err(failure.DbError.Corrupt(page: 0, message: "negative serial type"))
      } else {
        return Err(failure.DbError.Corrupt(page: 0, message: "reserved serial type"))
      }
    } else {
      var cell: value.Value = value.SqlNull
      if serial >= 1 and serial <= 4 {
        let int_width = serial
        if int_width > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        if column == alias {
          cell = value.SqlInt(rowid)
        } else if serial == 3 {
          var ival = 0
          var k = 0
          var top = 0
          while k < 3 {
            let byte = data.byte_at(body_cursor + k) ?? 0
            if k == 0 { top = byte }
            ival = ival.word_shl(8).word_or(byte)
            k += 1
          }
          if top.word_and(128) != 0 { ival = ival.word_or((0 - 1).word_shl(24)) }
          if real_flags[column] { cell = value.SqlReal(ival.float()) } else { cell = value.SqlInt(ival) }
        } else {
          let number = match bytes.unpack_signed(data, body_cursor, int_width, "big") {
            Ok(value_number) => value_number,
            Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) },
          }
          if real_flags[column] { cell = value.SqlReal(number.float()) } else { cell = value.SqlInt(number) }
        }
        body_cursor += int_width
      } else if serial == 0 {
        if column == alias { cell = value.SqlInt(rowid) }
      } else if serial == 5 {
        if 6 > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        if column == alias {
          cell = value.SqlInt(rowid)
        } else {
          var ival = 0
          var k = 0
          var top = 0
          while k < 6 {
            let byte = data.byte_at(body_cursor + k) ?? 0
            if k == 0 { top = byte }
            ival = ival.word_shl(8).word_or(byte)
            k += 1
          }
          if top.word_and(128) != 0 { ival = ival.word_or((0 - 1).word_shl(48)) }
          if real_flags[column] { cell = value.SqlReal(ival.float()) } else { cell = value.SqlInt(ival) }
        }
        body_cursor += 6
      } else if serial == 6 {
        if 8 > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        if column == alias {
          cell = value.SqlInt(rowid)
        } else {
          let number = match bytes.unpack_signed(data, body_cursor, 8, "big") {
            Ok(value_number) => value_number,
            Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) },
          }
          if real_flags[column] { cell = value.SqlReal(number.float()) } else { cell = value.SqlInt(number) }
        }
        body_cursor += 8
      } else if serial == 7 {
        if 8 > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        if column == alias {
          cell = value.SqlInt(rowid)
        } else {
          let parsed_float = match bytes.unpack_float(data, body_cursor, "binary64", "big") {
            Ok(number) => number,
            Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) },
          }
          if parsed_float != parsed_float {
            cell = value.SqlNull
          } else {
            cell = value.SqlReal(parsed_float)
          }
        }
        body_cursor += 8
      } else if serial == 8 or serial == 9 {
        if column == alias {
          cell = value.SqlInt(rowid)
        } else if real_flags[column] {
          cell = value.SqlReal(if serial == 8 { 0.0 } else { 1.0 })
        } else {
          cell = value.SqlInt(if serial == 8 { 0 } else { 1 })
        }
      } else if serial >= 12 {
        let is_blob = serial % 2 == 0
        let length = if is_blob { (serial - 12) / 2 } else { (serial - 13) / 2 }
        if length > total - body_cursor { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) }
        if column == alias {
          cell = value.SqlInt(rowid)
        } else {
          let body = data[body_cursor..body_cursor + length]
          if is_blob { cell = value.SqlBlob(body) } else { cell = value.SqlText(body) }
        }
        body_cursor += length
      } else if serial < 0 {
        return Err(failure.DbError.Corrupt(page: 0, message: "negative serial type"))
      } else {
        return Err(failure.DbError.Corrupt(page: 0, message: "reserved serial type"))
      }
      values += [cell]
    }
    column += 1
  }
  if cursor < header_size {
    let full = decode_row_mapped(data, alias, real_flags, needed_flags, width, rowid, include_rowid)?
    if full.len() == 0 {
      return Ok(SelectedRow(values: [], short: true))
    }
    var out: List[value.Value] = []
    var index = 0
    while index < width {
      if needed_flags[index] { out += [full[index]] }
      index += 1
    }
    if want_rowid and include_rowid { out += [full[width]] }
    return Ok(SelectedRow(values: out, short: false))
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

## Decodes the leading prefix columns of one SQLite record, validating the whole
## header and body layout exactly like decode.
export pure decode_prefix(data: Bytes, prefix: Int) -> Result[List[value.Value], failure.DbError] {
  let total = data.len()
  if total < 1 {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
  }
  let first_header = data.byte_at(0) ?? 0
  var header_size = 0
  var cursor = 0
  if first_header < 128 {
    header_size = first_header
    cursor = 1
  } else {
    var header_value = 0
    var parsed = false
    var i = 0
    while i < 9 and !parsed {
      if i >= total {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
      }
      let byte = data.byte_at(i) ?? 0
      if i == 8 {
        header_value = header_value.word_shl(8).word_or(byte)
        cursor = i + 1
        parsed = true
      } else {
        header_value = header_value.word_shl(7).word_or(byte.word_and(127))
        if byte.word_and(128) == 0 {
          cursor = i + 1
          parsed = true
        }
      }
      i += 1
    }
    if !parsed {
      return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
    }
    header_size = header_value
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
      var serial_done = false
      var j = 0
      while j < 9 and !serial_done {
        let pos = cursor + j
        if pos >= header_size {
          return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
        }
        let byte = data.byte_at(pos) ?? 0
        if j == 8 {
          serial_value = serial_value.word_shl(8).word_or(byte)
          cursor = pos + 1
          serial_done = true
        } else {
          serial_value = serial_value.word_shl(7).word_or(byte.word_and(127))
          if byte.word_and(128) == 0 {
            cursor = pos + 1
            serial_done = true
          }
        }
        j += 1
      }
      if !serial_done {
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
    let materialize = column < prefix
    if serial == 0 {
      if materialize {
        values += [value.SqlNull]
      }
    } else if serial >= 1 and serial <= 6 {
      let width = if serial == 1 { 1 } else if serial == 2 { 2 } else if serial == 3 { 3 } else if serial == 4 { 4 } else if serial == 5 { 6 } else { 8 }
      if width > total - body_cursor {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body"))
      }
      if materialize {
        if width == 1 {
          let raw_byte = data.byte_at(body_cursor) ?? 0
          let decoded = if raw_byte < 128 { raw_byte } else { raw_byte - 256 }
          values += [value.SqlInt(decoded)]
        } else if width == 2 or width == 4 or width == 8 {
          let decoded = match bytes.unpack_signed(data, body_cursor, width, "big") {
            Ok(number) => number,
            Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body")) },
          }
          values += [value.SqlInt(decoded)]
        } else {
          var ival = 0
          var k = 0
          var top = 0
          while k < width {
            let byte = data.byte_at(body_cursor + k) ?? 0
            if k == 0 { top = byte }
            ival = ival.word_shl(8).word_or(byte)
            k += 1
          }
          if top.word_and(128) != 0 {
            ival = ival.word_or((0 - 1).word_shl(width * 8))
          }
          values += [value.SqlInt(ival)]
        }
      }
      body_cursor += width
    } else if serial == 7 {
      if 8 > total - body_cursor {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body"))
      }
      if materialize {
        match bytes.unpack_float(data, body_cursor, "binary64", "big") {
          Ok(number) => { values += [if number != number { value.SqlNull } else { value.SqlReal(number) }] },
          Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) },
        }
      } else {
        match bytes.unpack_float(data, body_cursor, "binary64", "big") {
          Ok(_) => {},
          Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) },
        }
      }
      body_cursor += 8
    } else if serial == 8 {
      if materialize {
        values += [value.SqlInt(0)]
      }
    } else if serial == 9 {
      if materialize {
        values += [value.SqlInt(1)]
      }
    } else {
      let is_blob = serial % 2 == 0
      let length = if is_blob { (serial - 12) / 2 } else { (serial - 13) / 2 }
      if length > total - body_cursor {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body"))
      }
      if materialize {
        let body = data[body_cursor..body_cursor + length]
        if is_blob {
          values += [value.SqlBlob(body)]
        } else {
          values += [value.SqlText(body)]
        }
      }
      body_cursor += length
    }
    column += 1
  }
  if body_cursor != total {
    return Err(failure.DbError.Corrupt(page: 0, message: "record body length does not match header"))
  }
  Ok(values)
}
