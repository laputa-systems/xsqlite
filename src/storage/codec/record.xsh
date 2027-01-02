##! SQLite record encoding and decoding over the shared SQL value type.

use src.contracts.failure
use src.contracts.value
use src.storage.codec.varint

## Encodes values as one SQLite record with minimal serial types and big-endian bodies.
## NaN is stored as NULL, as SQLite does.
export pure encode(values: List[value.Value]) -> Result[Bytes, failure.DbError] {
  var serials: List[Int] = []
  var bodies: List[Bytes] = []
  for item in values {
    match item {
      value.SqlNull => {
        serials += [0]
      },
      value.SqlInt(number) => {
        let serial = int_serial(number)
        serials += [serial]
        if serial != 8 and serial != 9 {
          bodies += [int_body(number, serial_width(serial))]
        }
      },
      value.SqlReal(number) if number != number => {
        serials += [0]
      },
      value.SqlReal(number) => {
        match bytes.pack_float(number, "binary64", "big") {
          Ok(buffer) => {
            serials += [7]
            bodies += [buffer]
          }
          Err(error) => { return Err(failure.DbError.Misuse(message: error.message)) }
        }
      },
      value.SqlText(buffer) => {
        let len = buffer.len()
        if len > 4611686018427387897 {
          return Err(failure.DbError.TooBig(message: "text value exceeds the serial type range"))
        }
        serials += [13 + len * 2]
        if len > 0 { bodies += [buffer] }
      },
      value.SqlBlob(buffer) => {
        let len = buffer.len()
        if len > 4611686018427387897 {
          return Err(failure.DbError.TooBig(message: "blob value exceeds the serial type range"))
        }
        serials += [12 + len * 2]
        if len > 0 { bodies += [buffer] }
      }
    }
  }
  var header_tail: List[Int] = []
  var content_len = 0
  for serial in serials {
    if serial < 128 {
      header_tail += [serial]
      content_len += 1
    } else {
      let encoded = varint.encode(serial)
      let len = encoded.len()
      content_len += len
      var k = 0
      while k < len {
        header_tail += [encoded.byte_at(k) ?? 0]
        k += 1
      }
    }
  }
  var header_size = content_len + 1
  var header_prefix = varint.encode(header_size)
  if header_size >= 128 {
    loop {
      let candidate = content_len + header_prefix.len()
      if candidate == header_size {
        break
      }
      header_size = candidate
      header_prefix = varint.encode(header_size)
    }
  }
  var head: List[Int] = []
  var p = 0
  while p < header_prefix.len() {
    head += [header_prefix.byte_at(p) ?? 0]
    p += 1
  }
  for b in header_tail {
    head += [b]
  }
  let header_bytes = match bytes.from_ints(head) {
    Ok(buffer) => buffer,
    Err(error) => { return Err(failure.DbError.Misuse(message: error.message)) }
  }
  if bodies.len() == 0 { return Ok(header_bytes) }
  var chunks: List[Bytes] = [header_bytes]
  for body in bodies {
    chunks += [body]
  }
  Ok(bytes.concat(chunks))
}

## Decodes one complete SQLite record into values, reading a stored NaN as NULL.
export pure decode(data: Bytes) -> Result[List[value.Value], failure.DbError] {
  let total = data.len()
  let head = varint.decode_at(data, 0)?
  let header_size = head.value
  if header_size < head.next or header_size > total {
    return Err(failure.DbError.Corrupt(page: 0, message: "invalid record header size"))
  }
  let header = data[..header_size]
  var cursor = head.next
  var body_cursor = header_size
  var values: List[value.Value] = []
  while cursor < header_size {
    let item = varint.decode_at(header, cursor)?
    let serial = item.value
    cursor = item.next
    if serial < 0 {
      return Err(failure.DbError.Corrupt(page: 0, message: "negative serial type"))
    }
    if serial == 10 or serial == 11 {
      return Err(failure.DbError.Corrupt(page: 0, message: "reserved serial type"))
    }
    if serial == 0 {
      values += [value.SqlNull]
    } else if serial >= 1 and serial <= 6 {
      let width = serial_width(serial)
      if width > total - body_cursor {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body"))
      }
      let body = data[body_cursor..body_cursor + width]
      body_cursor += width
      values += [value.SqlInt(decode_signed(body))]
    } else if serial == 7 {
      if 8 > total - body_cursor {
        return Err(failure.DbError.Corrupt(page: 0, message: "truncated record body"))
      }
      let body = data[body_cursor..body_cursor + 8]
      body_cursor += 8
      match bytes.unpack_float(body, offset: 0, format: "binary64", endian: "big") {
        Ok(number) => { values += [if number != number { value.SqlNull } else { value.SqlReal(number) }] }
        Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "invalid float bits")) }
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

pure bytes_of(values: List[Int]) -> Bytes {
  match bytes.from_ints(values) {
    Ok(buffer) => buffer
    Err(_) => bytes.from_text("")
  }
}

pure int_serial(number: Int) -> Int {
  if number == 0 { return 8 }
  if number == 1 { return 9 }
  if number >= -128 and number <= 127 { return 1 }
  if number >= -32768 and number <= 32767 { return 2 }
  if number >= -8388608 and number <= 8388607 { return 3 }
  if number >= -2147483648 and number <= 2147483647 { return 4 }
  if number >= -140737488355328 and number <= 140737488355327 { return 5 }
  6
}

pure serial_width(serial: Int) -> Int {
  if serial == 1 { 1 } else if serial == 2 { 2 } else if serial == 3 { 3 } else if serial == 4 { 4 } else if serial == 5 { 6 } else { 8 }
}

pure int_body(number: Int, width: Int) -> Bytes {
  if width == 1 { return bytes_of([number.word_and(255)]) }
  if width == 2 { return bytes_of([number.word_shr(8).word_and(255), number.word_and(255)]) }
  if width == 3 { return bytes_of([number.word_shr(16).word_and(255), number.word_shr(8).word_and(255), number.word_and(255)]) }
  if width == 4 { return bytes_of([number.word_shr(24).word_and(255), number.word_shr(16).word_and(255), number.word_shr(8).word_and(255), number.word_and(255)]) }
  var out: List[Int] = []
  var shift = (width - 1) * 8
  while shift >= 0 {
    out += [number.word_shr(shift).word_and(255)]
    shift -= 8
  }
  bytes_of(out)
}

pure decode_signed(body: Bytes) -> Int {
  let width = body.len()
  var value = 0
  for i in range(width) {
    let byte = body.byte_at(i) ?? 0
    value = value.word_shl(8).word_or(byte)
  }
  if width < 8 {
    let top = body.byte_at(0) ?? 0
    if top.word_and(128) != 0 {
      value = value.word_or((0 - 1).word_shl(width * 8))
    }
  }
  value
}
