##! SQLite rollback journal format: headers, sector padding, page records, page checksums, super-journal pointers and hot-journal recovery plans.

use src.contracts.failure
use src.storage.codec.page as page_codec

const HEADER_FIXED_SIZE = 28
const MAX_U32 = 4294967295
const DERIVED_RECORD_COUNT = 4294967295

## The magic bytes at the start of every journal header and at the end of every super-journal pointer.
export pure magic() -> Bytes {
  bytes_of([217, 213, 5, 249, 32, 161, 99, 215])
}

## A decoded journal header. record_count is the raw nRec field; 4294967295 means the record count is derived from the journal file size.
export type Header = {record_count: Int, nonce: Int, initial_page_count: Int, sector_size: Int, page_size: Int}

## One journal page record: a page number, the original page image and the stored checksum.
export type PageRecord = {page_number: Int, data: Bytes, checksum: Int}

## A decoded page record, the offset after it and whether its stored checksum matches the header nonce.
export type DecodedRecord = {record: PageRecord, next: Int, checksum_valid: Bool}

## The super-journal pointer SQLite writes at the end of a journal in a multi-database transaction.
export type SuperJournal = {page_number: Int, name: Str, checksum: Int}

## How a journal image is classified for hot-journal recovery. Finished journals have no rollback effect, hot journals replay every declared chunk, and torn journals begin hot but stop partway through declared content.
export enum JournalState { Finished, Hot, Torn }

## The rollback SQLite hot-journal playback performs. target_page_count is null when no header parsed; pages are restored in order.
export type RecoveryPlan = {state: JournalState, target_page_count: Int?, pages: List[PageRecord]}

## Returns SQLite's journalHdrOffset result: zero stays zero, other offsets advance to the first sector boundary at or after current.
export pure header_offset(current: Int, sector_size: Int) -> Result[Int, failure.DbError] {
  if current < 0 {
    return Err(failure.DbError.Range(message: "journal offset must not be negative"))
  }
  if !valid_sector_size(sector_size) {
    return Err(failure.DbError.Corrupt(page: 0, message: f"invalid journal sector size {sector_size}"))
  }
  Ok(sector_offset(current, sector_size))
}

## Decodes the first header sector of a journal.
export pure decode_header(data: Bytes) -> Result[Header, failure.DbError] {
  parse_first_header(data)
}

## Encodes a header followed by zero padding to sector_size bytes.
export pure encode_header(header: Header) -> Result[Bytes, failure.DbError] {
  validate_header(header)?
  let fixed = bytes.concat([
    magic(),
    be_bytes(header.record_count, 4),
    be_bytes(header.nonce, 4),
    be_bytes(header.initial_page_count, 4),
    be_bytes(header.sector_size, 4),
    be_bytes(header.page_size, 4),
  ])
  let padding = zero_bytes(header.sector_size - HEADER_FIXED_SIZE)?
  Ok(bytes.concat([fixed, padding]))
}

## Computes SQLite's pager_cksum: the nonce plus page data bytes at page_size-200, page_size-400 and so on while the offset stays positive, modulo 2^32.
export pure page_checksum(data: Bytes, nonce: Int) -> Result[Int, failure.DbError] {
  check_u32(nonce, "journal checksum nonce")?
  if !valid_page_size(data.len()) {
    return Err(failure.DbError.Range(message: f"invalid journal page size {data.len()}"))
  }
  Ok(checksum_unchecked(data, nonce))
}

## Builds a page record with a checksum computed from nonce.
export pure make_record(page_number: Int, data: Bytes, nonce: Int) -> Result[PageRecord, failure.DbError] {
  check_page_number(page_number, data.len())?
  let checksum = page_checksum(data, nonce)?
  Ok(PageRecord(page_number: page_number, data: data, checksum: checksum))
}

## Encodes one page record as page number, page data and the stored checksum, all big-endian fields fixed width.
export pure encode_record(record: PageRecord) -> Result[Bytes, failure.DbError] {
  check_page_number(record.page_number, record.data.len())?
  check_u32(record.checksum, "journal record checksum")?
  Ok(bytes.concat([be_bytes(record.page_number, 4), record.data, be_bytes(record.checksum, 4)]))
}

## Decodes one complete page record at offset and verifies its checksum against nonce.
export pure decode_record(data: Bytes, offset: Int, page_size: Int, nonce: Int) -> Result[DecodedRecord, failure.DbError] {
  if !valid_page_size(page_size) {
    return Err(failure.DbError.Range(message: f"invalid journal page size {page_size}"))
  }
  check_u32(nonce, "journal checksum nonce")?
  let record_size = page_size + 8
  if offset < 0 or offset > data.len() - record_size {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated journal page record"))
  }
  let page_number = read_u32(data, offset)
  let page_data = data[offset + 4..offset + 4 + page_size]
  let checksum = read_u32(data, offset + 4 + page_size)
  let valid = checksum_unchecked(page_data, nonce) == checksum
  Ok(DecodedRecord(
    record: PageRecord(page_number: page_number, data: page_data, checksum: checksum),
    next: offset + record_size,
    checksum_valid: valid,
  ))
}

## Reports whether name matches SQLite's super-journal suffix: a filename whose last 12 bytes are "-mj", six hex digits, "9" and two hex digits.
export pure is_super_journal_name(name: Str) -> Bool {
  is_super_journal_name_bytes(bytes.from_text(name))
}

## Computes SQLite's super-journal name checksum, summing each byte as a signed 8-bit integer modulo 2^32.
export pure super_journal_checksum(name: Str) -> Result[Int, failure.DbError] {
  let raw = name_bytes(name)?
  Ok(checksum_signed(raw))
}

## Builds a super-journal pointer with the lock-byte page number for page_size and the name checksum.
export pure make_super_journal(page_size: Int, name: Str) -> Result[SuperJournal, failure.DbError] {
  let page_number = page_codec.lock_byte_page(page_size)?
  let raw = name_bytes(name)?
  if !is_super_journal_name_bytes(raw) {
    return Err(failure.DbError.Corrupt(page: 0, message: "super-journal name does not match SQLite's -mj pattern"))
  }
  Ok(SuperJournal(page_number: page_number, name: name, checksum: checksum_signed(raw)))
}

## Encodes a super-journal pointer: page number, name bytes, name length, checksum and journal magic.
export pure encode_super_journal(pointer: SuperJournal) -> Result[Bytes, failure.DbError] {
  let raw = name_bytes(pointer.name)?
  if !is_super_journal_name_bytes(raw) {
    return Err(failure.DbError.Corrupt(page: 0, message: "super-journal name does not match SQLite's -mj pattern"))
  }
  if raw.len() > MAX_U32 {
    return Err(failure.DbError.TooBig(message: "super-journal name is too long"))
  }
  if pointer.page_number == 0 {
    return Err(failure.DbError.Range(message: "super-journal page number must be positive"))
  }
  check_u32(pointer.page_number, "super-journal page number")?
  check_u32(pointer.checksum, "super-journal checksum")?
  if pointer.checksum != checksum_signed(raw) {
    return Err(failure.DbError.Corrupt(page: 0, message: "super-journal checksum does not match its name"))
  }
  Ok(bytes.concat([
    be_bytes(pointer.page_number, 4),
    raw,
    be_bytes(raw.len(), 4),
    be_bytes(pointer.checksum, 4),
    magic(),
  ]))
}

## Decodes the super-journal pointer at the end of a journal, or null when absent or invalid, as SQLite's readSuperJournal treats it.
export pure decode_super_journal(data: Bytes) -> SuperJournal? {
  let size = data.len()
  if size < 16 {
    return null
  }
  let name_len = read_u32(data, size - 16)
  if name_len == 0 or name_len > size - 16 or name_len + 20 > size {
    return null
  }
  let stored_checksum = read_u32(data, size - 12)
  if data[size - 8..] != magic() {
    return null
  }
  let name_start = size - 16 - name_len
  let raw = data[name_start..size - 16]
  for byte in raw {
    if byte == 0 {
      return null
    }
  }
  if !is_super_journal_name_bytes(raw) {
    return null
  }
  if checksum_signed(raw) != stored_checksum {
    return null
  }
  let name = match raw.utf8() {
    Ok(text) => text
    Err(_) => { return null }
  }
  let page_number = read_u32(data, size - 20 - name_len)
  SuperJournal(page_number: page_number, name: name, checksum: stored_checksum)
}

## Classifies a journal image and returns the rollback SQLite's hot-journal playback performs. super_journal_exists tells whether the file named by a valid super-journal pointer exists; when it does not, SQLite skips playback and finalizes the journal.
export pure recovery(data: Bytes, super_journal_exists: Bool) -> RecoveryPlan {
  let size = data.len()
  if size == 0 or (data.byte_at(0) ?? 0) == 0 {
    return RecoveryPlan(state: Finished, target_page_count: null, pages: [])
  }
  if decode_super_journal(data) != null and !super_journal_exists {
    return RecoveryPlan(state: Finished, target_page_count: null, pages: [])
  }
  let first_header = match parse_first_header(data) {
    Ok(header) => header
    Err(_) => { return RecoveryPlan(state: Torn, target_page_count: null, pages: []) }
  }
  var pages: List[PageRecord] = []
  var torn = false
  var sector_size = first_header.sector_size
  var page_size = first_header.page_size
  var nonce = first_header.nonce
  var record_count = first_header.record_count
  let db_size = first_header.initial_page_count
  let target = first_header.initial_page_count
  var offset = sector_size
  let sj_page = match page_codec.lock_byte_page(page_size) {
    Ok(number) => number
    Err(_) => 0
  }
  var first_chunk = true
  var done = false
  while !done {
    if !first_chunk {
      let next_offset = sector_offset(offset, sector_size)
      if next_offset + sector_size > size {
        done = true
        break
      }
      offset = next_offset
      if data[offset..offset + 8] != magic() {
        done = true
        break
      }
      record_count = read_u32(data, offset + 8)
      nonce = read_u32(data, offset + 12)
      offset += sector_size
    }
    first_chunk = false
    var nrec = record_count
    if nrec == DERIVED_RECORD_COUNT {
      let available = size - sector_size
      let derived_record_size = page_size + 8
      if available > 0 {
        nrec = available / derived_record_size
        if available % derived_record_size != 0 {
          torn = true
        }
      } else if available < 0 {
        nrec = 0
        torn = true
      } else {
        nrec = 0
      }
    }
    let record_size = page_size + 8
    var index = 0
    while index < nrec {
      if offset + record_size > size {
        torn = true
        done = true
        break
      }
      let page_number = read_u32(data, offset)
      let page_data = data[offset + 4..offset + 4 + page_size]
      let stored_checksum = read_u32(data, offset + 4 + page_size)
      offset += record_size
      index += 1
      if page_number == 0 or page_number == sj_page {
        torn = true
        done = true
        break
      }
      if page_number > db_size {
        continue
      }
      if checksum_unchecked(page_data, nonce) != stored_checksum {
        torn = true
        done = true
        break
      }
      pages += [PageRecord(page_number: page_number, data: page_data, checksum: stored_checksum)]
    }
  }
  let state = if torn { Torn } else { Hot }
  RecoveryPlan(state: state, target_page_count: target, pages: pages)
}

pure parse_first_header(data: Bytes) -> Result[Header, failure.DbError] {
  let size = data.len()
  if size < HEADER_FIXED_SIZE {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated journal header"))
  }
  if data[..8] != magic() {
    return Err(failure.DbError.Corrupt(page: 0, message: "journal header magic does not match"))
  }
  let header = Header(
    record_count: read_u32(data, 8),
    nonce: read_u32(data, 12),
    initial_page_count: read_u32(data, 16),
    sector_size: read_u32(data, 20),
    page_size: read_u32(data, 24),
  )
  validate_header(header)?
  if size < header.sector_size {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated journal header sector"))
  }
  Ok(header)
}

pure validate_header(header: Header) -> Result[Unit, failure.DbError] {
  check_u32(header.record_count, "journal record count")?
  check_u32(header.nonce, "journal checksum nonce")?
  check_u32(header.initial_page_count, "journal initial page count")?
  if !valid_sector_size(header.sector_size) {
    return Err(failure.DbError.Corrupt(page: 0, message: f"invalid journal sector size {header.sector_size}"))
  }
  if !valid_page_size(header.page_size) {
    return Err(failure.DbError.Corrupt(page: 0, message: f"invalid journal page size {header.page_size}"))
  }
  Ok(())
}

pure check_u32(value: Int, label: Str) -> Result[Unit, failure.DbError] {
  if value < 0 or value > MAX_U32 {
    return Err(failure.DbError.Range(message: f"{label} is outside the unsigned 32-bit range"))
  }
  Ok(())
}

pure check_page_number(page_number: Int, page_size: Int) -> Result[Unit, failure.DbError] {
  if page_number < 1 or page_number > MAX_U32 {
    return Err(failure.DbError.Range(message: "journal page number is outside 1 to 4294967295"))
  }
  if !valid_page_size(page_size) {
    return Err(failure.DbError.Range(message: f"invalid journal page size {page_size}"))
  }
  let lock = match page_codec.lock_byte_page(page_size) {
    Ok(number) => number
    Err(_) => 0
  }
  if page_number == lock {
    return Err(failure.DbError.Unsupported(feature: "lock-byte page", message: f"page {page_number} is the lock-byte page and is never journaled"))
  }
  Ok(())
}

pure valid_page_size(size: Int) -> Bool {
  match page_codec.lock_byte_page(size) {
    Ok(_) => true
    Err(_) => false
  }
}

pure valid_sector_size(size: Int) -> Bool {
  size >= 32 and size <= 65536 and size.word_and(size - 1) == 0
}

pure sector_offset(current: Int, sector_size: Int) -> Int {
  if current == 0 {
    0
  } else {
    ((current - 1) / sector_size + 1) * sector_size
  }
}

pure checksum_unchecked(data: Bytes, nonce: Int) -> Int {
  var sum = nonce
  var offset = data.len() - 200
  while offset > 0 {
    sum += data.byte_at(offset) ?? 0
    offset -= 200
  }
  sum % 4294967296
}

pure checksum_signed(raw: Bytes) -> Int {
  var sum = 0
  for byte in raw {
    if byte >= 128 {
      sum -= 256 - byte
    } else {
      sum += byte
    }
  }
  let wrapped = sum % 4294967296
  if wrapped < 0 { wrapped + 4294967296 } else { wrapped }
}

pure name_bytes(name: Str) -> Result[Bytes, failure.DbError] {
  let raw = bytes.from_text(name)
  if raw.len() == 0 {
    return Err(failure.DbError.Corrupt(page: 0, message: "super-journal name is empty"))
  }
  for byte in raw {
    if byte == 0 {
      return Err(failure.DbError.Corrupt(page: 0, message: "super-journal name contains a NUL byte"))
    }
  }
  Ok(raw)
}

pure is_super_journal_name_bytes(raw: Bytes) -> Bool {
  let size = raw.len()
  if size < 12 {
    return false
  }
  if (raw.byte_at(size - 12) ?? 0) != 45 or (raw.byte_at(size - 11) ?? 0) != 109 or (raw.byte_at(size - 10) ?? 0) != 106 {
    return false
  }
  if (raw.byte_at(size - 3) ?? 0) != 57 {
    return false
  }
  var index = size - 9
  while index < size {
    if !is_hex_digit(raw.byte_at(index) ?? 0) {
      return false
    }
    index += 1
  }
  true
}

pure is_hex_digit(byte: Int) -> Bool {
  (byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 70) or (byte >= 97 and byte <= 102)
}

pure read_u32(data: Bytes, offset: Int) -> Int {
  let a = data.byte_at(offset) ?? 0
  let b = data.byte_at(offset + 1) ?? 0
  let c = data.byte_at(offset + 2) ?? 0
  let d = data.byte_at(offset + 3) ?? 0
  a * 16777216 + b * 65536 + c * 256 + d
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

pure zero_bytes(count: Int) -> Result[Bytes, failure.DbError] {
  match bytes.zero(count) {
    Ok(buffer) => Ok(buffer)
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
}

pure bytes_of(values: List[Int]) -> Bytes {
  match bytes.from_ints(values) {
    Ok(buffer) => buffer
    Err(_) => bytes.from_text("")
  }
}
