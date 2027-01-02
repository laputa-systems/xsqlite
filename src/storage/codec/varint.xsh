##! Bounds-checked SQLite variable-length integers.

use src.contracts.failure

## A decoded varint and the offset of the first byte after it.
export type DecodedVarint = {value: Int, next: Int}

## Encodes a signed 64-bit integer as SQLite's big-endian 1 to 9 byte varint.
export pure encode(value: Int) -> Bytes {
  if value.word_shr(56) != 0 {
    var out: List[Int] = [0, 0, 0, 0, 0, 0, 0, 0, 0]
    out[8] = value.word_and(255)
    var v = value.word_shr(8)
    var i = 7
    while i >= 0 {
      out[i] = v.word_and(127).word_or(128)
      v = v.word_shr(7)
      i -= 1
    }
    return bytes_of(out)
  }
  var chunks: List[Int] = []
  var v = value
  loop {
    chunks += [v.word_and(127).word_or(128)]
    v = v.word_shr(7)
    break when v == 0
  }
  let n = chunks.len()
  var out: List[Int] = []
  for i in range(n) {
    let chunk = chunks[n - 1 - i]
    if i == n - 1 {
      out += [chunk.word_and(127)]
    } else {
      out += [chunk]
    }
  }
  bytes_of(out)
}

## Decodes the varint at the start of data.
export pure decode(data: Bytes) -> Result[DecodedVarint, failure.DbError] {
  decode_at(data, 0)
}

## Decodes one varint starting at offset, failing when data ends inside it.
export pure decode_at(data: Bytes, offset: Int) -> Result[DecodedVarint, failure.DbError] {
  let total = data.len()
  if offset < 0 or offset >= total {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
  }
  let first_byte = data.byte_at(offset) ?? 0
  if first_byte < 128 {
    return Ok(DecodedVarint(value: first_byte, next: offset + 1))
  }
  if offset + 1 < total {
    let second_byte = data.byte_at(offset + 1) ?? 0
    if second_byte < 128 {
      return Ok(DecodedVarint(value: first_byte.word_and(127).word_shl(7).word_or(second_byte), next: offset + 2))
    }
  }
  var acc = 0
  for i in range(9) {
    let pos = offset + i
    if pos >= total {
      return Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
    }
    let byte = data.byte_at(pos) ?? 0
    if i == 8 {
      acc = acc.word_shl(8).word_or(byte)
      return Ok(DecodedVarint(value: acc, next: pos + 1))
    }
    acc = acc.word_shl(7).word_or(byte.word_and(127))
    if byte.word_and(128) == 0 {
      return Ok(DecodedVarint(value: acc, next: pos + 1))
    }
  }
  Err(failure.DbError.Corrupt(page: 0, message: "truncated varint"))
}

pure bytes_of(values: List[Int]) -> Bytes {
  match bytes.from_ints(values) {
    Ok(buffer) => buffer
    Err(_) => bytes.from_text("")
  }
}
