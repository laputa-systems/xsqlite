##! Lean SQLite record decoder for hot tree and query row paths. It produces the
##! same values and Corrupt messages as storage.codec.record.decode while inlining
##! varint scanning and signed integer bodies to avoid per-field call overhead.

use src.contracts.failure
use src.contracts.value

## Decodes one complete SQLite record into values, reading a stored NaN as NULL.
export pure decode(data: Bytes) -> Result[List[value.Value], failure.DbError] {
  let total = data.len()
  var header_value = 0
  var header_next = 0
  var parsed = false
  var i = 0
  while i < 9 and !parsed {
    if i >= total {
      return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
    }
    let byte = data.byte_at(i) ?? 0
    if i == 8 {
      header_value = header_value.word_shl(8).word_or(byte)
      header_next = i + 1
      parsed = true
    } else {
      header_value = header_value.word_shl(7).word_or(byte.word_and(127))
      if byte.word_and(128) == 0 {
        header_next = i + 1
        parsed = true
      }
    }
    i += 1
  }
  if !parsed {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
  }
  let header_size = header_value
  if header_size < header_next or header_size > total {
    return Err(failure.DbError.Corrupt(page: 0, message: "invalid record header size"))
  }
  var cursor = header_next
  var body_cursor = header_size
  var values: List[value.Value] = []
  while cursor < header_size {
    var serial = 0
    var serial_next = 0
    var serial_done = false
    var j = 0
    while j < 9 and !serial_done {
      let pos = cursor + j
      if pos >= header_size {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
      }
      let byte = data.byte_at(pos) ?? 0
      if j == 8 {
        serial = serial.word_shl(8).word_or(byte)
        serial_next = pos + 1
        serial_done = true
      } else {
        serial = serial.word_shl(7).word_or(byte.word_and(127))
        if byte.word_and(128) == 0 {
          serial_next = pos + 1
          serial_done = true
        }
      }
      j += 1
    }
    if !serial_done {
      return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
    }
    cursor = serial_next
    if serial < 0 {
      return Err(failure.DbError.Corrupt(page: 0, message: "negative serial type"))
    }
    if serial == 10 or serial == 11 {
      return Err(failure.DbError.Corrupt(page: 0, message: "reserved serial type"))
    }
    if serial == 0 {
      values += [value.SqlNull]
    } else if serial >= 1 and serial <= 6 {
      let width = if serial == 1 { 1 } else if serial == 2 { 2 } else if serial == 3 { 3 } else if serial == 4 { 4 } else if serial == 5 { 6 } else { 8 }
      if width > total - body_cursor {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body"))
      }
      var ival = 0
      var k = 0
      while k < width {
        ival = ival.word_shl(8).word_or(data.byte_at(body_cursor + k) ?? 0)
        k += 1
      }
      if width < 8 {
        let top = data.byte_at(body_cursor) ?? 0
        if top.word_and(128) != 0 {
          ival = ival.word_or((0 - 1).word_shl(width * 8))
        }
      }
      body_cursor += width
      values += [value.SqlInt(ival)]
    } else if serial == 7 {
      if 8 > total - body_cursor {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body"))
      }
      let body = data[body_cursor..body_cursor + 8]
      body_cursor += 8
      match bytes.unpack_float(body, offset: 0, format: "binary64", endian: "big") {
        Ok(number) => { values += [if number != number { value.SqlNull } else { value.SqlReal(number) }] }
        Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) },
      }
    } else if serial == 8 {
      values += [value.SqlInt(0)]
    } else if serial == 9 {
      values += [value.SqlInt(1)]
    } else {
      let is_blob = serial % 2 == 0
      let length = if is_blob { (serial - 12) / 2 } else { (serial - 13) / 2 }
      if length > total - body_cursor {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body"))
      }
      let body = data[body_cursor..body_cursor + length]
      body_cursor += length
      if is_blob {
        values += [value.SqlBlob(body)]
      } else {
        values += [value.SqlText(body)]
      }
    }
  }
  if body_cursor != total {
    return Err(failure.DbError.Corrupt(page: 0, message: "record body length does not match header"))
  }
  Ok(values)
}
