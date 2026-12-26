##! SQLite database header decoding, validation and encoding.

use src.contracts.failure

## The typed fields of the 100-byte SQLite database header.
export type DbHeader = {
  page_size: Int,
  write_version: Int,
  read_version: Int,
  reserved_bytes: Int,
  usable_size: Int,
  max_embedded_payload: Int,
  min_embedded_payload: Int,
  leaf_payload_fraction: Int,
  change_counter: Int,
  page_count: Int,
  freelist_trunk: Int,
  freelist_pages: Int,
  schema_cookie: Int,
  schema_format: Int,
  default_cache_size: Int,
  largest_root_page: Int,
  text_encoding: Int,
  user_version: Int,
  incremental_vacuum: Int,
  application_id: Int,
  version_valid_for: Int,
  sqlite_version: Int
}

## Decodes the first 100 bytes of a database image, accepting what SQLite opens for reading.
## Schema format and text encoding are zero until the first table is created.
export pure decode(data: Bytes) -> Result[DbHeader, failure.DbError] {
  if data.len() < 100 {
    return Err(failure.DbError.Corrupt(page: 1, message: "truncated database header"))
  }
  if data[..16].hex() != "53514c69746520666f726d6174203300" {
    return Err(failure.DbError.NotADatabase(message: "file is not a database"))
  }
  for i in range(72, 92) {
    if (data.byte_at(i) ?? 0) != 0 {
      return Err(failure.DbError.Unsupported(feature: "reserved header bytes", message: "reserved header bytes are not zero"))
    }
  }
  let raw_size = read_u16(data, 16)
  let page_size = if raw_size == 1 { 65536 } else { raw_size }
  let reserved_bytes = read_u8(data, 20)
  let usable_size = page_size - reserved_bytes
  let header = DbHeader(
    page_size: page_size,
    write_version: read_u8(data, 18),
    read_version: read_u8(data, 19),
    reserved_bytes: reserved_bytes,
    usable_size: usable_size,
    max_embedded_payload: read_u8(data, 21),
    min_embedded_payload: read_u8(data, 22),
    leaf_payload_fraction: read_u8(data, 23),
    change_counter: read_u32(data, 24),
    page_count: read_u32(data, 28),
    freelist_trunk: read_u32(data, 32),
    freelist_pages: read_u32(data, 36),
    schema_cookie: read_u32(data, 40),
    schema_format: read_u32(data, 44),
    default_cache_size: signed32(read_u32(data, 48)),
    largest_root_page: read_u32(data, 52),
    text_encoding: read_u32(data, 56),
    user_version: signed32(read_u32(data, 60)),
    incremental_vacuum: read_u32(data, 64),
    application_id: read_u32(data, 68),
    version_valid_for: read_u32(data, 92),
    sqlite_version: read_u32(data, 96),
  )
  validate_header(header, false)?
  Ok(header)
}

## Validates a header for writing, requiring consistent auto-vacuum fields and refusing newer write versions.
export pure validate_for_write(header: DbHeader) -> Result[Unit, failure.DbError] {
  validate_header(header, true)
}

## Encodes a validated header as its 100-byte database header image.
export pure encode(header: DbHeader) -> Result[Bytes, failure.DbError] {
  validate_for_write(header)?
  let raw_size = if header.page_size == 65536 { 1 } else { header.page_size }
  let mutables = [
    header.write_version,
    header.read_version,
    header.reserved_bytes,
    header.max_embedded_payload,
    header.min_embedded_payload,
    header.leaf_payload_fraction,
  ]
  var parts: List[Bytes] = [magic_bytes(), be_bytes(raw_size, 2), bytes_of(mutables)]
  parts += [be_bytes(header.change_counter, 4)]
  parts += [be_bytes(header.page_count, 4)]
  parts += [be_bytes(header.freelist_trunk, 4)]
  parts += [be_bytes(header.freelist_pages, 4)]
  parts += [be_bytes(header.schema_cookie, 4)]
  parts += [be_bytes(header.schema_format, 4)]
  parts += [be_bytes(header.default_cache_size, 4)]
  parts += [be_bytes(header.largest_root_page, 4)]
  parts += [be_bytes(header.text_encoding, 4)]
  parts += [be_bytes(header.user_version, 4)]
  parts += [be_bytes(header.incremental_vacuum, 4)]
  parts += [be_bytes(header.application_id, 4)]
  parts += [bytes_of([0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])]
  parts += [be_bytes(header.version_valid_for, 4)]
  parts += [be_bytes(header.sqlite_version, 4)]
  Ok(bytes.concat(parts))
}

pure validate_header(header: DbHeader, for_write: Bool) -> Result[Unit, failure.DbError] {
  if !page_size_is_valid(header.page_size) {
    return Err(failure.DbError.NotADatabase(message: f"invalid page size {header.page_size}"))
  }
  if header.reserved_bytes < 0 or header.reserved_bytes > 255 {
    return Err(failure.DbError.Corrupt(page: 1, message: "reserved byte count is outside 0 to 255"))
  }
  if header.usable_size != header.page_size - header.reserved_bytes {
    return Err(failure.DbError.Corrupt(page: 1, message: "usable size does not match page size and reserved bytes"))
  }
  if header.usable_size < 480 {
    return Err(failure.DbError.NotADatabase(message: f"usable size {header.usable_size} is less than 480"))
  }
  if header.max_embedded_payload != 64 or header.min_embedded_payload != 32 or header.leaf_payload_fraction != 32 {
    return Err(failure.DbError.NotADatabase(message: "payload fractions must be 64, 32 and 32"))
  }
  if header.write_version < 0 or header.write_version > 255 {
    return Err(failure.DbError.Corrupt(page: 1, message: "file format write version is outside 0 to 255"))
  }
  if for_write and header.write_version > 2 {
    return Err(failure.DbError.Unsupported(feature: "file format write version", message: f"write version {header.write_version} is newer than supported"))
  }
  if header.read_version < 0 {
    return Err(failure.DbError.Corrupt(page: 1, message: "file format read version is negative"))
  }
  if header.read_version > 2 {
    return Err(failure.DbError.NotADatabase(message: f"read version {header.read_version} is newer than supported"))
  }
  if header.schema_format < 0 {
    return Err(failure.DbError.Corrupt(page: 1, message: "schema format is negative"))
  }
  if header.schema_format > 4 {
    return Err(failure.DbError.Unsupported(feature: "schema format", message: f"schema format {header.schema_format} is newer than format 4"))
  }
  if header.text_encoding < 0 {
    return Err(failure.DbError.Corrupt(page: 1, message: "text encoding is negative"))
  }
  if header.text_encoding == 2 or header.text_encoding == 3 {
    return Err(failure.DbError.Unsupported(feature: "text encoding", message: "UTF-16 database encoding is not supported"))
  }
  if header.text_encoding > 3 {
    return Err(failure.DbError.Unsupported(feature: "text encoding", message: f"unknown text encoding {header.text_encoding}"))
  }
  if header.incremental_vacuum < 0 or header.incremental_vacuum > 4294967295 {
    return Err(failure.DbError.Corrupt(page: 1, message: "incremental vacuum flag is outside the unsigned 32-bit range"))
  }
  if header.default_cache_size < -2147483648 or header.default_cache_size > 2147483647 {
    return Err(failure.DbError.Corrupt(page: 1, message: "default cache size is outside the signed 32-bit range"))
  }
  if header.user_version < -2147483648 or header.user_version > 2147483647 {
    return Err(failure.DbError.Corrupt(page: 1, message: "user version is outside the signed 32-bit range"))
  }
  if header.change_counter < 0 or header.change_counter > 4294967295
    or header.page_count < 0 or header.page_count > 4294967295
    or header.freelist_trunk < 0 or header.freelist_trunk > 4294967295
    or header.freelist_pages < 0 or header.freelist_pages > 4294967295
    or header.schema_cookie < 0 or header.schema_cookie > 4294967295
    or header.largest_root_page < 0 or header.largest_root_page > 4294967295
    or header.application_id < 0 or header.application_id > 4294967295
    or header.version_valid_for < 0 or header.version_valid_for > 4294967295
    or header.sqlite_version < 0 or header.sqlite_version > 4294967295 {
    return Err(failure.DbError.Corrupt(page: 1, message: "header field is outside the unsigned 32-bit range"))
  }
  if for_write and header.incremental_vacuum > 1 {
    return Err(failure.DbError.Unsupported(feature: "incremental_vacuum", message: "incremental vacuum flag is not zero or one"))
  }
  if for_write and header.largest_root_page == 0 and header.incremental_vacuum != 0 {
    return Err(failure.DbError.Unsupported(feature: "incremental_vacuum", message: "incremental vacuum requires an auto-vacuum database"))
  }
  if for_write and header.largest_root_page > header.page_count {
    return Err(failure.DbError.Unsupported(feature: "auto_vacuum", message: "auto-vacuum largest root page is past the page count"))
  }
  Ok(())
}

pure page_size_is_valid(size: Int) -> Bool {
  size == 512 or size == 1024 or size == 2048 or size == 4096 or size == 8192 or size == 16384 or size == 32768 or size == 65536
}

pure magic_bytes() -> Bytes {
  bytes_of([83, 81, 76, 105, 116, 101, 32, 102, 111, 114, 109, 97, 116, 32, 51, 0])
}

pure bytes_of(values: List[Int]) -> Bytes {
  match bytes.from_ints(values) {
    Ok(buffer) => buffer
    Err(_) => bytes.from_text("")
  }
}

pure be_bytes(value: Int, width: Int) -> Bytes {
  var out: List[Int] = []
  var shift = (width - 1) * 8
  while shift >= 0 {
    out += [value.word_shr(shift).word_and(255)]
    shift -= 8
  }
  bytes_of(out)
}

pure read_u8(data: Bytes, offset: Int) -> Int {
  data.byte_at(offset) ?? 0
}

pure read_u16(data: Bytes, offset: Int) -> Int {
  let high = read_u8(data, offset)
  let low = read_u8(data, offset + 1)
  high * 256 + low
}

pure read_u32(data: Bytes, offset: Int) -> Int {
  let a = read_u8(data, offset)
  let b = read_u8(data, offset + 1)
  let c = read_u8(data, offset + 2)
  let d = read_u8(data, offset + 3)
  a * 16777216 + b * 65536 + c * 256 + d
}

pure signed32(value: Int) -> Int {
  if value >= 2147483648 { value - 4294967296 } else { value }
}
