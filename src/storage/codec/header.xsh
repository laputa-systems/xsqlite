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
  if data[72..92].hex() != "0000000000000000000000000000000000000000" {
    return Err(failure.DbError.Unsupported(feature: "reserved header bytes", message: "reserved header bytes are not zero"))
  }
  let raw_size = (data.byte_at(16) ?? 0) * 256 + (data.byte_at(17) ?? 0)
  let page_size = if raw_size == 1 { 65536 } else { raw_size }
  let write_version = data.byte_at(18) ?? 0
  let read_version = data.byte_at(19) ?? 0
  let reserved_bytes = data.byte_at(20) ?? 0
  let usable_size = page_size - reserved_bytes
  let max_embedded = data.byte_at(21) ?? 0
  let min_embedded = data.byte_at(22) ?? 0
  let fraction = data.byte_at(23) ?? 0
  let change_counter = (data.byte_at(24) ?? 0) * 16777216 + (data.byte_at(25) ?? 0) * 65536 + (data.byte_at(26) ?? 0) * 256 + (data.byte_at(27) ?? 0)
  let page_count = (data.byte_at(28) ?? 0) * 16777216 + (data.byte_at(29) ?? 0) * 65536 + (data.byte_at(30) ?? 0) * 256 + (data.byte_at(31) ?? 0)
  let freelist_trunk = (data.byte_at(32) ?? 0) * 16777216 + (data.byte_at(33) ?? 0) * 65536 + (data.byte_at(34) ?? 0) * 256 + (data.byte_at(35) ?? 0)
  let freelist_pages = (data.byte_at(36) ?? 0) * 16777216 + (data.byte_at(37) ?? 0) * 65536 + (data.byte_at(38) ?? 0) * 256 + (data.byte_at(39) ?? 0)
  let schema_cookie = (data.byte_at(40) ?? 0) * 16777216 + (data.byte_at(41) ?? 0) * 65536 + (data.byte_at(42) ?? 0) * 256 + (data.byte_at(43) ?? 0)
  let schema_format = (data.byte_at(44) ?? 0) * 16777216 + (data.byte_at(45) ?? 0) * 65536 + (data.byte_at(46) ?? 0) * 256 + (data.byte_at(47) ?? 0)
  let cache_raw = (data.byte_at(48) ?? 0) * 16777216 + (data.byte_at(49) ?? 0) * 65536 + (data.byte_at(50) ?? 0) * 256 + (data.byte_at(51) ?? 0)
  let default_cache_size = if cache_raw >= 2147483648 { cache_raw - 4294967296 } else { cache_raw }
  let largest_root_page = (data.byte_at(52) ?? 0) * 16777216 + (data.byte_at(53) ?? 0) * 65536 + (data.byte_at(54) ?? 0) * 256 + (data.byte_at(55) ?? 0)
  let text_encoding = (data.byte_at(56) ?? 0) * 16777216 + (data.byte_at(57) ?? 0) * 65536 + (data.byte_at(58) ?? 0) * 256 + (data.byte_at(59) ?? 0)
  let user_raw = (data.byte_at(60) ?? 0) * 16777216 + (data.byte_at(61) ?? 0) * 65536 + (data.byte_at(62) ?? 0) * 256 + (data.byte_at(63) ?? 0)
  let user_version = if user_raw >= 2147483648 { user_raw - 4294967296 } else { user_raw }
  let incremental_vacuum = (data.byte_at(64) ?? 0) * 16777216 + (data.byte_at(65) ?? 0) * 65536 + (data.byte_at(66) ?? 0) * 256 + (data.byte_at(67) ?? 0)
  let application_id = (data.byte_at(68) ?? 0) * 16777216 + (data.byte_at(69) ?? 0) * 65536 + (data.byte_at(70) ?? 0) * 256 + (data.byte_at(71) ?? 0)
  let version_valid_for = (data.byte_at(92) ?? 0) * 16777216 + (data.byte_at(93) ?? 0) * 65536 + (data.byte_at(94) ?? 0) * 256 + (data.byte_at(95) ?? 0)
  let sqlite_version = (data.byte_at(96) ?? 0) * 16777216 + (data.byte_at(97) ?? 0) * 65536 + (data.byte_at(98) ?? 0) * 256 + (data.byte_at(99) ?? 0)
  let header = DbHeader(
    page_size: page_size,
    write_version: write_version,
    read_version: read_version,
    reserved_bytes: reserved_bytes,
    usable_size: usable_size,
    max_embedded_payload: max_embedded,
    min_embedded_payload: min_embedded,
    leaf_payload_fraction: fraction,
    change_counter: change_counter,
    page_count: page_count,
    freelist_trunk: freelist_trunk,
    freelist_pages: freelist_pages,
    schema_cookie: schema_cookie,
    schema_format: schema_format,
    default_cache_size: default_cache_size,
    largest_root_page: largest_root_page,
    text_encoding: text_encoding,
    user_version: user_version,
    incremental_vacuum: incremental_vacuum,
    application_id: application_id,
    version_valid_for: version_valid_for,
    sqlite_version: sqlite_version,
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
  var out: List[Int] = [
    83, 81, 76, 105, 116, 101, 32, 102, 111, 114, 109, 97, 116, 32, 51, 0,
    raw_size.word_shr(8).word_and(255), raw_size.word_and(255),
    header.write_version.word_and(255),
    header.read_version.word_and(255),
    header.reserved_bytes.word_and(255),
    header.max_embedded_payload.word_and(255),
    header.min_embedded_payload.word_and(255),
    header.leaf_payload_fraction.word_and(255),
  ]
  out += u32_be(header.change_counter)
  out += u32_be(header.page_count)
  out += u32_be(header.freelist_trunk)
  out += u32_be(header.freelist_pages)
  out += u32_be(header.schema_cookie)
  out += u32_be(header.schema_format)
  out += u32_be(header.default_cache_size)
  out += u32_be(header.largest_root_page)
  out += u32_be(header.text_encoding)
  out += u32_be(header.user_version)
  out += u32_be(header.incremental_vacuum)
  out += u32_be(header.application_id)
  out += [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
  out += u32_be(header.version_valid_for)
  out += u32_be(header.sqlite_version)
  match bytes.from_ints(out) {
    Ok(buffer) => Ok(buffer),
    Err(error) => Err(failure.DbError.Corrupt(page: 1, message: "header fields do not fit the header image: " + error.message))
  }
}

pure validate_header(header: DbHeader, for_write: Bool) -> Result[Unit, failure.DbError] {
  let page_size = header.page_size
  if page_size != 512 and page_size != 1024 and page_size != 2048 and page_size != 4096 and page_size != 8192 and page_size != 16384 and page_size != 32768 and page_size != 65536 {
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

pure u32_be(value: Int) -> List[Int] {
  [value.word_shr(24).word_and(255), value.word_shr(16).word_and(255), value.word_shr(8).word_and(255), value.word_and(255)]
}
