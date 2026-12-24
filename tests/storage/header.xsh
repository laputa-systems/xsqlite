use src.contracts.failure
use src.storage.codec.header

const header_hex = "53514c69746520666f726d61742033001000010100402020000000010000000200000000000000000000000100000004ffffffff00000000000000010000002a00000000075bcd15000000000000000000000000000000000000000000000001002e8a14"

test header_hand_vector { |_|
  let raw = bytes_from_hex(header_hex)
  let decoded = header.decode(raw)?
  assert decoded.page_size == 4096, "page size is 4096"
  assert decoded.write_version == 1 and decoded.read_version == 1, "versions are 1"
  assert decoded.reserved_bytes == 0 and decoded.usable_size == 4096, "reserved bytes are zero"
  assert decoded.max_embedded_payload == 64 and decoded.min_embedded_payload == 32 and decoded.leaf_payload_fraction == 32, "payload fractions match"
  assert decoded.change_counter == 1, "change counter is 1"
  assert decoded.page_count == 2, "page count is 2"
  assert decoded.freelist_trunk == 0 and decoded.freelist_pages == 0, "freelist is empty"
  assert decoded.schema_cookie == 1 and decoded.schema_format == 4, "schema cookie and format match"
  assert decoded.default_cache_size == -1, "default cache size is signed"
  assert decoded.largest_root_page == 0, "no auto-vacuum largest root"
  assert decoded.text_encoding == 1, "text encoding is UTF-8"
  assert decoded.user_version == 42, "user version is 42"
  assert decoded.incremental_vacuum == 0, "incremental vacuum is off"
  assert decoded.application_id == 123456789, "application id matches"
  assert decoded.version_valid_for == 1, "version-valid-for matches"
  assert decoded.sqlite_version == 3050004, "SQLite version matches"
  let encoded = header.encode(decoded)?
  assert encoded.hex() == header_hex, "header re-encodes byte exactly"
  for prefix in range(raw.len()) {
    assert header.decode(raw[..prefix]) is Err(_), f"header prefix {prefix} must fail"
  }
}

test header_page_sizes_and_reserved { |_|
  let raw = bytes_from_hex(header_hex)
  let big = patched(raw, 16, [0, 1])
  let big_header = header.decode(big)?
  assert big_header.page_size == 65536 and big_header.usable_size == 65536, "raw page size 1 means 65536"
  assert (header.encode(big_header)?).hex() == big.hex(), "page size 65536 encodes as 1"
  let reserved = patched(raw, 20, [32])
  let reserved_header = header.decode(reserved)?
  assert reserved_header.usable_size == 4064, "usable size subtracts reserved bytes"
  assert (header.encode(reserved_header)?).hex() == reserved.hex(), "reserved bytes round trip"
  let too_small = patched(patched(raw, 16, [2, 0]), 20, [33])
  assert header.decode(too_small) is Err(_), "usable size below 480 fails"
  let small_ok = patched(patched(raw, 16, [2, 0]), 20, [32])
  assert header.decode(small_ok)?.usable_size == 480, "usable size exactly 480 is allowed"
  for size_bytes in [[2, 1], [0, 0], [3, 0], [127, 255]] {
    let bad = patched(raw, 16, size_bytes)
    assert header.decode(bad) is Err(_), "invalid page size encoding fails"
  }
}

test header_rejects_invalid_fields { |_|
  let raw = bytes_from_hex(header_hex)
  let bad_magic = patched(raw, 0, [0])
  let magic_result = match header.decode(bad_magic) {
    Err(failure.DbError.NotADatabase {..}) => true
    else => false
  }
  assert magic_result, "bad magic is NotADatabase"
  for offset in [21, 22, 23] {
    let bad = patched(raw, offset, [1])
    assert header.decode(bad) is Err(_), f"payload fraction at {offset} must be validated"
  }
  let write_future = header.decode(patched(raw, 18, [3]))?
  let write_result = match header.validate_for_write(write_future) {
    Err(failure.DbError.Unsupported {..}) => true
    else => false
  }
  assert write_result, "future write version is readable but refused for writing"
  let read_future = patched(raw, 19, [3])
  let read_result = match header.decode(read_future) {
    Err(failure.DbError.NotADatabase {..}) => true
    else => false
  }
  assert read_result, "future read version is NotADatabase"
  assert header.decode(patched(raw, 18, [0]))?.write_version == 0, "zero write version is readable"
  assert header.decode(patched(raw, 19, [0]))?.read_version == 0, "zero read version is readable"
  assert header.decode(patched(raw, 19, [2]))?.read_version == 2, "read version above write version is readable"
  let accepted_wal = header.decode(patched(patched(raw, 18, [2]), 19, [2]))?
  assert accepted_wal.write_version == 2 and accepted_wal.read_version == 2, "write-ahead log versions are accepted"
  assert header.decode(patched(raw, 44, [0, 0, 0, 0]))?.schema_format == 0, "schema format 0 marks a database without a schema"
  let schema_future = header.decode(patched(raw, 44, [0, 0, 0, 5]))
  let schema_result = match schema_future {
    Err(failure.DbError.Unsupported {..}) => true
    else => false
  }
  assert schema_result, "schema format above 4 is Unsupported"
  for format in range(1, 5) {
    let accepted = header.decode(patched(raw, 44, [0, 0, 0, format]))?
    assert accepted.schema_format == format, "schema formats 1 to 4 decode"
  }
  for encoding in [[0, 0, 0, 2], [0, 0, 0, 3], [0, 0, 0, 4]] {
    let result = header.decode(patched(raw, 56, encoding))
    let unsupported = match result {
      Err(failure.DbError.Unsupported {..}) => true
      else => false
    }
    assert unsupported, "UTF-16 and unknown future encodings are Unsupported"
  }
  assert header.decode(patched(raw, 56, [0, 0, 0, 0]))?.text_encoding == 0, "text encoding 0 marks a database without a schema"
  assert header.decode(patched(raw, 72, [1])) is Err(_), "nonzero reserved header byte fails"
}

test header_refuses_unsupported_writes { |_|
  let raw = bytes_from_hex(header_hex)
  let auto_vacuum = header.decode(patched(raw, 52, [0, 0, 0, 3]))?
  assert auto_vacuum.largest_root_page == 3, "auto-vacuum largest root page decodes for reading"
  let auto_result = match header.encode(auto_vacuum) {
    Err(failure.DbError.Unsupported {..}) => true
    else => false
  }
  assert auto_result, "encoding an auto-vacuum header is Unsupported"
  let rewrite_result = match header.validate_for_write(auto_vacuum) {
    Err(failure.DbError.Unsupported {..}) => true
    else => false
  }
  assert rewrite_result, "write validation refuses auto-vacuum"
  let incremental = header.decode(patched(raw, 64, [0, 0, 0, 1]))?
  assert incremental.incremental_vacuum == 1, "incremental vacuum flag decodes for reading"
  let incremental_result = match header.encode(incremental) {
    Err(failure.DbError.Unsupported {..}) => true
    else => false
  }
  assert incremental_result, "encoding an incremental-vacuum header is Unsupported"
  assert header.decode(patched(raw, 64, [0, 0, 0, 2]))?.incremental_vacuum == 2, "any nonzero incremental vacuum flag is readable"
}

test header_random_round_trips { |_|
  var state = 777
  let page_sizes = [512, 1024, 2048, 4096, 8192, 16384, 32768, 65536]
  for sample in range(100) {
    state = next_state(state)
    let page_size = page_sizes[state % 8] ?? 4096
    state = next_state(state)
    let max_reserved = if page_size - 480 > 255 { 255 } else { page_size - 480 }
    let reserved = if max_reserved > 0 { state % (max_reserved + 1) } else { 0 }
    state = next_state(state)
    let write_version = 1 + state % 2
    state = next_state(state)
    let read_version = 1 + state % write_version
    state = next_state(state)
    let schema_format = 1 + state % 4
    state = next_state(state)
    let change_counter = state * 2
    state = next_state(state)
    let page_count = state * 2
    state = next_state(state)
    let schema_cookie = state * 2
    state = next_state(state)
    let cache_size = (state % 2147483648) - 1073741824
    state = next_state(state)
    let user_version = (state % 2147483648) - 1073741824
    state = next_state(state)
    let application_id = state * 2
    state = next_state(state)
    let sqlite_version = state * 2
    let original = header.DbHeader(
      page_size: page_size,
      write_version: write_version,
      read_version: read_version,
      reserved_bytes: reserved,
      usable_size: page_size - reserved,
      max_embedded_payload: 64,
      min_embedded_payload: 32,
      leaf_payload_fraction: 32,
      change_counter: change_counter,
      page_count: page_count,
      freelist_trunk: 0,
      freelist_pages: 0,
      schema_cookie: schema_cookie,
      schema_format: schema_format,
      default_cache_size: cache_size,
      largest_root_page: 0,
      text_encoding: 1,
      user_version: user_version,
      incremental_vacuum: 0,
      application_id: application_id,
      version_valid_for: change_counter,
      sqlite_version: sqlite_version,
    )
    let encoded = header.encode(original)?
    let decoded = header.decode(encoded)?
    assert decoded.page_size == original.page_size, "page size round trips"
    assert decoded.reserved_bytes == original.reserved_bytes, "reserved bytes round trip"
    assert decoded.usable_size == original.usable_size, "usable size round trips"
    assert decoded.write_version == original.write_version, "write version round trips"
    assert decoded.read_version == original.read_version, "read version round trips"
    assert decoded.schema_format == original.schema_format, "schema format round trips"
    assert decoded.change_counter == original.change_counter, "change counter round trips"
    assert decoded.page_count == original.page_count, "page count round trips"
    assert decoded.schema_cookie == original.schema_cookie, "schema cookie round trips"
    assert decoded.default_cache_size == original.default_cache_size, "cache size round trips"
    assert decoded.user_version == original.user_version, "user version round trips"
    assert decoded.application_id == original.application_id, "application id round trips"
    assert decoded.sqlite_version == original.sqlite_version, "SQLite version round trips"
    for prefix in range(encoded.len()) {
      assert header.decode(encoded[..prefix]) is Err(_), "generated header prefix must fail"
    }
  }
}

test header_encode_rejects_bad_ranges { |_|
  let raw = bytes_from_hex(header_hex)
  let base = header.decode(raw)?
  let bad_usable = header.DbHeader(
    page_size: base.page_size,
    write_version: base.write_version,
    read_version: base.read_version,
    reserved_bytes: base.reserved_bytes,
    usable_size: 4095,
    max_embedded_payload: base.max_embedded_payload,
    min_embedded_payload: base.min_embedded_payload,
    leaf_payload_fraction: base.leaf_payload_fraction,
    change_counter: base.change_counter,
    page_count: base.page_count,
    freelist_trunk: base.freelist_trunk,
    freelist_pages: base.freelist_pages,
    schema_cookie: base.schema_cookie,
    schema_format: base.schema_format,
    default_cache_size: base.default_cache_size,
    largest_root_page: base.largest_root_page,
    text_encoding: base.text_encoding,
    user_version: base.user_version,
    incremental_vacuum: base.incremental_vacuum,
    application_id: base.application_id,
    version_valid_for: base.version_valid_for,
    sqlite_version: base.sqlite_version,
  )
  assert header.encode(bad_usable) is Err(_), "mismatched usable size fails encoding"
  assert header.decode(patched(raw, 48, [128, 0, 0, 0]))?.default_cache_size == -2147483648, "minimum signed cache size decodes"
}

test header_single_byte_corruptions { |_|
  let raw = bytes_from_hex(header_hex)
  let octets = [byte for byte in raw]
  for i in range(octets.len()) {
    for replacement in range(256) {
      var mutated: List[Int] = []
      for j in range(octets.len()) {
        if j == i {
          mutated += [replacement]
        } else {
          mutated += [octets[j]]
        }
      }
      let buffer = bytes.from_ints(mutated) ?? bytes.from_text("")
      let outcome = match header.decode(buffer) {
        Ok(decoded) => decoded.page_size
        Err(_) => -1
      }
      assert outcome >= -1, "a corrupted header yields a value or a typed failure"
    }
  }
}

pure next_state(state: Int) -> Int {
  (state * 1103515245 + 12345) % 2147483648
}

pure bytes_from_hex(text: Str) -> Bytes {
  let raw = bytes.from_text(text)
  let n = raw.len()
  var out: List[Int] = []
  var i = 0
  while i + 1 < n {
    let high = hex_value(raw.byte_at(i) ?? 0)
    let low = hex_value(raw.byte_at(i + 1) ?? 0)
    out += [high * 16 + low]
    i += 2
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}

pure hex_value(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { byte - 48 } else if byte >= 97 and byte <= 102 { byte - 87 } else { byte - 55 }
}

pure patched(data: Bytes, offset: Int, replacement: List[Int]) -> Bytes {
  var out: List[Int] = []
  for i in range(data.len()) {
    if i >= offset and i < offset + replacement.len() {
      out += [replacement[i - offset]]
    } else {
      out += [data.byte_at(i) ?? 0]
    }
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}
