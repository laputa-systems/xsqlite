##! SQLite WAL file, frame and wal-index codec: headers, cumulative checksums in both byte orders, salts, commit frames, recovery validity and wal-index hash layout. Wal-index fields use the little-endian host layout SQLite writes on the supported targets.

use src.contracts.failure

## The size in bytes of a WAL file header.
export const WAL_HEADER_SIZE = 32
## The size in bytes of a WAL frame header.
export const WAL_FRAME_HEADER_SIZE = 24
## The WAL format version SQLite reads and writes.
export const WAL_VERSION = 3007000
## The size in bytes of one wal-index header copy.
export const WAL_INDEX_HEADER_SIZE = 48
## The size in bytes of the wal-index checkpoint info.
export const WAL_INDEX_CHECKPOINT_INFO_SIZE = 40
## The size in bytes of the wal-index header area: two header copies and checkpoint info.
export const WAL_INDEX_HEADER_AREA_SIZE = 136
## The size in bytes of one wal-index page in the shared-memory file.
export const WAL_INDEX_PAGE_SIZE = 32768
## The byte offset of the wal-index lock byte range.
export const WAL_INDEX_LOCK_OFFSET = 120
## The byte offset of the wal-index hash table inside every wal-index page.
export const WAL_INDEX_HASH_OFFSET = 16384
## The number of frames indexed by each wal-index page after the first.
export const WAL_INDEX_FRAMES_PER_PAGE = 4096
## The number of frames indexed by the first wal-index page.
export const WAL_INDEX_FRAMES_FIRST_PAGE = 4062
## The number of hash slots in every wal-index page.
export const WAL_INDEX_HASH_SLOTS = 8192
## The hash multiplier SQLite applies to a page number.
export const WAL_INDEX_HASH_MULTIPLIER = 383
## The wal-index header version SQLite reads and writes.
export const WAL_INDEX_VERSION = 3007000
## The number of read marks in the wal-index checkpoint info.
export const WAL_READ_MARK_COUNT = 5
## The read mark value that marks a slot unused.
export const READ_MARK_NOT_USED = 4294967295

## A pair of cumulative WAL checksum words.
export type Checksum = {s1: Int, s2: Int}

## The 32-byte WAL file header.
export type WalHeader = {
  magic: Int,
  version: Int,
  page_size: Int,
  checkpoint_sequence: Int,
  salt: Bytes,
  checksum: Checksum,
  big_endian_checksums: Bool,
}

## A 24-byte WAL frame header.
export type FrameHeader = {
  page_number: Int,
  database_size: Int,
  salt: Bytes,
  checksum: Checksum,
}

## One valid WAL frame with its page image and cumulative checksum.
export type WalFrame = {
  index: Int,
  page_number: Int,
  database_size: Int,
  salt: Bytes,
  checksum: Checksum,
  page: Bytes,
  commit: Bool,
}

## An encoded WAL frame and the cumulative checksum after it.
export type EncodedFrame = {bytes: Bytes, checksum: Checksum}

## The result of scanning a WAL image the way SQLite recovery does.
export type WalScan = {
  header: WalHeader?,
  frames: List[WalFrame],
  complete_frames: Int,
  last_commit_frame: Int,
  database_size: Int,
  last_commit_checksum: Checksum,
}

## A 48-byte wal-index header copy.
export type WalIndexHeader = {
  version: Int,
  unused: Int,
  change_counter: Int,
  initialized: Bool,
  big_endian_checksums: Bool,
  page_size: Int,
  max_frame: Int,
  database_size: Int,
  frame_checksum: Checksum,
  salt: Bytes,
  checksum: Checksum,
}

## The 40-byte wal-index checkpoint info.
export type WalIndexCkptInfo = {
  n_backfill: Int,
  read_marks: List[Int],
  n_backfill_attempted: Int,
}

## Computes SQLite's cumulative WAL checksum over data in the chosen word byte order.
export pure checksum(data: Bytes, big_endian: Bool, previous: Checksum) -> Result[Checksum, failure.DbError] {
  if data.len() == 0 or data.len() % 8 != 0 {
    return Err(failure.DbError.Range(message: f"checksum input length {data.len()} is not a positive multiple of 8"))
  }
  if previous.s1 < 0 or previous.s1 > 4294967295 or previous.s2 < 0 or previous.s2 > 4294967295 {
    return Err(failure.DbError.Range(message: "checksum input words are outside the unsigned 32-bit range"))
  }
  var s1 = previous.s1
  var s2 = previous.s2
  var offset = 0
  let total = data.len()
  while offset < total {
    let w1 = read_word(data, offset, big_endian)
    let w2 = read_word(data, offset + 4, big_endian)
    s1 = (s1 + w1 + s2).word_and(4294967295)
    s2 = (s2 + w2 + s1).word_and(4294967295)
    offset += 8
  }
  Ok(Checksum(s1: s1, s2: s2))
}

## Encodes a 32-byte WAL header with a freshly computed header checksum.
export pure encode_header(page_size: Int, checkpoint_sequence: Int, salt: Bytes, big_endian: Bool) -> Result[Bytes, failure.DbError] {
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Range(message: f"WAL page size {page_size} is not a supported power of two"))
  }
  if checkpoint_sequence < 0 or checkpoint_sequence > 4294967295 {
    return Err(failure.DbError.Range(message: "WAL checkpoint sequence is outside the unsigned 32-bit range"))
  }
  if salt.len() != 8 {
    return Err(failure.DbError.Range(message: f"WAL salt has length {salt.len()}, expected 8"))
  }
  let magic = if big_endian { 931071619 } else { 931071618 }
  let prefix = bytes.concat([
    be_bytes(magic, 4),
    be_bytes(WAL_VERSION, 4),
    be_bytes(page_size, 4),
    be_bytes(checkpoint_sequence, 4),
    salt,
  ])
  let sum = checksum(prefix, big_endian, Checksum(s1: 0, s2: 0))?
  Ok(bytes.concat([prefix, be_bytes(sum.s1, 4), be_bytes(sum.s2, 4)]))
}

## Decodes and strictly validates a 32-byte WAL header.
export pure decode_header(data: Bytes) -> Result[WalHeader, failure.DbError] {
  if data.len() < WAL_HEADER_SIZE {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated WAL header"))
  }
  let magic = read_word(data, 0, true)
  if magic.word_and(4294967294) != 931071618 {
    return Err(failure.DbError.NotADatabase(message: "invalid WAL magic"))
  }
  let version = read_word(data, 4, true)
  let page_size = read_word(data, 8, true)
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Corrupt(page: 0, message: f"invalid WAL page size {page_size}"))
  }
  let big_endian = magic.word_and(1) == 1
  let stored = Checksum(s1: read_word(data, 24, true), s2: read_word(data, 28, true))
  let computed = checksum(data[..24], big_endian, Checksum(s1: 0, s2: 0))?
  if computed.s1 != stored.s1 or computed.s2 != stored.s2 {
    return Err(failure.DbError.Corrupt(page: 0, message: "WAL header checksum mismatch"))
  }
  if version != WAL_VERSION {
    return Err(failure.DbError.CantOpen(message: f"unsupported WAL format version {version}"))
  }
  Ok(WalHeader(
    magic: magic,
    version: version,
    page_size: page_size,
    checkpoint_sequence: read_word(data, 12, true),
    salt: data.slice(16, 8),
    checksum: stored,
    big_endian_checksums: big_endian,
  ))
}

## Encodes a 24-byte WAL frame header.
export pure encode_frame_header(header: FrameHeader) -> Result[Bytes, failure.DbError] {
  if header.page_number <= 0 or header.page_number > 4294967295 {
    return Err(failure.DbError.Range(message: "WAL frame page number is outside 1 to 4294967295"))
  }
  if header.database_size < 0 or header.database_size > 4294967295 {
    return Err(failure.DbError.Range(message: "WAL frame database size is outside the unsigned 32-bit range"))
  }
  if header.salt.len() != 8 {
    return Err(failure.DbError.Range(message: f"WAL frame salt has length {header.salt.len()}, expected 8"))
  }
  if !checksum_in_range(header.checksum) {
    return Err(failure.DbError.Range(message: "WAL frame checksum words are outside the unsigned 32-bit range"))
  }
  Ok(bytes.concat([
    be_bytes(header.page_number, 4),
    be_bytes(header.database_size, 4),
    header.salt,
    be_bytes(header.checksum.s1, 4),
    be_bytes(header.checksum.s2, 4),
  ]))
}

## Decodes a 24-byte WAL frame header without judging the frame.
export pure decode_frame_header(data: Bytes) -> Result[FrameHeader, failure.DbError] {
  if data.len() < WAL_FRAME_HEADER_SIZE {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated WAL frame header"))
  }
  Ok(FrameHeader(
    page_number: read_word(data, 0, true),
    database_size: read_word(data, 4, true),
    salt: data.slice(8, 8),
    checksum: Checksum(s1: read_word(data, 16, true), s2: read_word(data, 20, true)),
  ))
}

## Returns the byte offset of a 1-based WAL frame in a file with page_size pages.
export pure frame_offset(frame_index: Int, page_size: Int) -> Result[Int, failure.DbError] {
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Range(message: f"WAL page size {page_size} is not a supported power of two"))
  }
  if frame_index <= 0 or frame_index > 4294967295 {
    return Err(failure.DbError.Range(message: "WAL frame index is outside 1 to 4294967295"))
  }
  Ok(WAL_HEADER_SIZE + (frame_index - 1) * (page_size + WAL_FRAME_HEADER_SIZE))
}

## Returns the number of complete WAL frames in a file of byte_length bytes.
export pure frame_count(byte_length: Int, page_size: Int) -> Result[Int, failure.DbError] {
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Range(message: f"WAL page size {page_size} is not a supported power of two"))
  }
  if byte_length < 0 {
    return Err(failure.DbError.Range(message: "WAL byte length must not be negative"))
  }
  if byte_length <= WAL_HEADER_SIZE {
    return Ok(0)
  }
  Ok((byte_length - WAL_HEADER_SIZE) / (page_size + WAL_FRAME_HEADER_SIZE))
}

## Decodes and validates one 1-based WAL frame from a WAL image given the prior cumulative checksum.
export pure decode_frame(data: Bytes, header: WalHeader, index: Int, previous: Checksum) -> Result[WalFrame, failure.DbError] {
  let offset = frame_offset(index, header.page_size)?
  let end = offset + WAL_FRAME_HEADER_SIZE + header.page_size
  if data.len() < end {
    return Err(failure.DbError.Corrupt(page: 0, message: f"truncated WAL frame {index}"))
  }
  if header.salt.len() != 8 {
    return Err(failure.DbError.Corrupt(page: 0, message: "WAL header salt is malformed"))
  }
  let frame_header = decode_frame_header(data.slice(offset, WAL_FRAME_HEADER_SIZE))?
  if frame_header.salt.hex() != header.salt.hex() {
    return Err(failure.DbError.Corrupt(page: 0, message: f"WAL frame {index} salt does not match the WAL header"))
  }
  if frame_header.page_number == 0 {
    return Err(failure.DbError.Corrupt(page: 0, message: f"WAL frame {index} page number is zero"))
  }
  let page = data.slice(offset + WAL_FRAME_HEADER_SIZE, header.page_size)
  let prefix_sum = checksum(data.slice(offset, 8), header.big_endian_checksums, previous)?
  let sum = checksum(page, header.big_endian_checksums, prefix_sum)?
  if sum.s1 != frame_header.checksum.s1 or sum.s2 != frame_header.checksum.s2 {
    return Err(failure.DbError.Corrupt(page: 0, message: f"WAL frame {index} checksum mismatch"))
  }
  Ok(WalFrame(
    index: index,
    page_number: frame_header.page_number,
    database_size: frame_header.database_size,
    salt: frame_header.salt,
    checksum: sum,
    page: page,
    commit: frame_header.database_size != 0,
  ))
}

## Encodes one WAL frame from page_data, extending the cumulative checksum from previous.
export pure encode_frame(header: WalHeader, page_number: Int, database_size: Int, page_data: Bytes, previous: Checksum) -> Result[EncodedFrame, failure.DbError] {
  if !page_size_is_valid(header.page_size) {
    return Err(failure.DbError.Range(message: f"WAL page size {header.page_size} is not a supported power of two"))
  }
  if page_data.len() != header.page_size {
    return Err(failure.DbError.Range(message: f"WAL frame page data has length {page_data.len()}, expected {header.page_size}"))
  }
  if header.salt.len() != 8 {
    return Err(failure.DbError.Range(message: "WAL header salt must have length 8"))
  }
  if page_number <= 0 or page_number > 4294967295 {
    return Err(failure.DbError.Range(message: "WAL frame page number is outside 1 to 4294967295"))
  }
  if database_size < 0 or database_size > 4294967295 {
    return Err(failure.DbError.Range(message: "WAL frame database size is outside the unsigned 32-bit range"))
  }
  let prefix = bytes.concat([be_bytes(page_number, 4), be_bytes(database_size, 4)])
  let prefix_sum = checksum(prefix, header.big_endian_checksums, previous)?
  let sum = checksum(page_data, header.big_endian_checksums, prefix_sum)?
  let frame_header = encode_frame_header(FrameHeader(
    page_number: page_number,
    database_size: database_size,
    salt: header.salt,
    checksum: sum,
  ))?
  Ok(EncodedFrame(bytes: bytes.concat([frame_header, page_data]), checksum: sum))
}

## Scans a WAL image as SQLite recovery does: ignores a damaged header, stops at the first invalid frame, and tracks the last commit.
export pure recover(data: Bytes) -> Result[WalScan, failure.DbError] {
  let zero = Checksum(s1: 0, s2: 0)
  let empty = WalScan(
    header: null,
    frames: [],
    complete_frames: 0,
    last_commit_frame: 0,
    database_size: 0,
    last_commit_checksum: zero,
  )
  if data.len() <= WAL_HEADER_SIZE {
    return Ok(empty)
  }
  let magic = read_word(data, 0, true)
  if magic.word_and(4294967294) != 931071618 {
    return Ok(empty)
  }
  let page_size = read_word(data, 8, true)
  if !page_size_is_valid(page_size) {
    return Ok(empty)
  }
  let big_endian = magic.word_and(1) == 1
  let header_stored = Checksum(s1: read_word(data, 24, true), s2: read_word(data, 28, true))
  let header_sum = checksum(data[..24], big_endian, zero)?
  if header_sum.s1 != header_stored.s1 or header_sum.s2 != header_stored.s2 {
    return Ok(empty)
  }
  let version = read_word(data, 4, true)
  if version != WAL_VERSION {
    return Err(failure.DbError.CantOpen(message: f"unsupported WAL format version {version}"))
  }
  let header = WalHeader(
    magic: magic,
    version: version,
    page_size: page_size,
    checkpoint_sequence: read_word(data, 12, true),
    salt: data.slice(16, 8),
    checksum: header_stored,
    big_endian_checksums: big_endian,
  )
  let complete = frame_count(data.len(), page_size)?
  var previous = header_sum
  var frames: List[WalFrame] = []
  var last_commit_frame = 0
  var database_size = 0
  var last_commit_checksum = zero
  var index = 1
  while index <= complete {
    match decode_frame(data, header, index, previous) {
      Ok(frame) => {
        previous = frame.checksum
        frames += [frame]
        if frame.commit {
          last_commit_frame = frame.index
          database_size = frame.database_size
          last_commit_checksum = frame.checksum
        }
        index += 1
      }
      Err(_) => {
        index = complete + 1
      }
    }
  }
  Ok(WalScan(
    header: header,
    frames: frames,
    complete_frames: complete,
    last_commit_frame: last_commit_frame,
    database_size: database_size,
    last_commit_checksum: last_commit_checksum,
  ))
}

## Returns SQLite's wal-index hash slot for a database page number.
export pure wal_index_hash(page_number: Int) -> Result[Int, failure.DbError] {
  if page_number <= 0 or page_number > 4294967295 {
    return Err(failure.DbError.Range(message: "wal-index hash page number is outside 1 to 4294967295"))
  }
  Ok((page_number * WAL_INDEX_HASH_MULTIPLIER).word_and(WAL_INDEX_HASH_SLOTS - 1))
}

## Returns the next wal-index hash slot in SQLite's linear probe sequence.
export pure wal_index_next_hash(slot: Int) -> Result[Int, failure.DbError] {
  if slot < 0 or slot >= WAL_INDEX_HASH_SLOTS {
    return Err(failure.DbError.Range(message: f"wal-index hash slot {slot} is outside 0 to {WAL_INDEX_HASH_SLOTS - 1}"))
  }
  Ok((slot + 1).word_and(WAL_INDEX_HASH_SLOTS - 1))
}

## Returns the wal-index page that indexes a 1-based WAL frame.
export pure wal_index_frame_page(frame: Int) -> Result[Int, failure.DbError] {
  if frame <= 0 or frame > 4294967295 {
    return Err(failure.DbError.Range(message: "wal-index frame number is outside 1 to 4294967295"))
  }
  Ok((frame + WAL_INDEX_FRAMES_PER_PAGE - WAL_INDEX_FRAMES_FIRST_PAGE - 1) / WAL_INDEX_FRAMES_PER_PAGE)
}

## Returns the 1-based index stored in a hash slot for a WAL frame's wal-index page.
export pure wal_index_slot_value(frame: Int) -> Result[Int, failure.DbError] {
  let page = wal_index_frame_page(frame)?
  let zero = if page == 0 { 0 } else { WAL_INDEX_FRAMES_FIRST_PAGE + (page - 1) * WAL_INDEX_FRAMES_PER_PAGE }
  Ok(frame - zero)
}

## Returns the shared-memory byte offset of the page number array entry for a WAL frame.
export pure wal_index_page_number_offset(frame: Int) -> Result[Int, failure.DbError] {
  let page = wal_index_frame_page(frame)?
  if page == 0 {
    return Ok(WAL_INDEX_HEADER_AREA_SIZE + (frame - 1) * 4)
  }
  let relative = (frame - 1 - WAL_INDEX_FRAMES_FIRST_PAGE) % WAL_INDEX_FRAMES_PER_PAGE
  Ok(page * WAL_INDEX_PAGE_SIZE + relative * 4)
}

## Returns the shared-memory byte offset of a hash slot on a wal-index page.
export pure wal_index_hash_slot_offset(page: Int, slot: Int) -> Result[Int, failure.DbError] {
  if page < 0 or page > 4294967295 {
    return Err(failure.DbError.Range(message: "wal-index page number is outside the unsigned 32-bit range"))
  }
  if slot < 0 or slot >= WAL_INDEX_HASH_SLOTS {
    return Err(failure.DbError.Range(message: f"wal-index hash slot {slot} is outside 0 to {WAL_INDEX_HASH_SLOTS - 1}"))
  }
  Ok(page * WAL_INDEX_PAGE_SIZE + WAL_INDEX_HASH_OFFSET + slot * 2)
}

## Encodes a 48-byte wal-index header copy with a freshly computed native checksum.
export pure encode_index_header(header: WalIndexHeader) -> Result[Bytes, failure.DbError] {
  if header.version != WAL_INDEX_VERSION {
    return Err(failure.DbError.Unsupported(feature: "wal-index version", message: f"wal-index version {header.version} is not supported"))
  }
  if !page_size_is_valid(header.page_size) {
    return Err(failure.DbError.Range(message: f"wal-index page size {header.page_size} is not a supported power of two"))
  }
  if header.salt.len() != 8 {
    return Err(failure.DbError.Range(message: f"wal-index salt has length {header.salt.len()}, expected 8"))
  }
  if header.unused < 0 or header.unused > 4294967295
    or header.change_counter < 0 or header.change_counter > 4294967295
    or header.max_frame < 0 or header.max_frame > 4294967295
    or header.database_size < 0 or header.database_size > 4294967295
    or !checksum_in_range(header.frame_checksum) {
    return Err(failure.DbError.Range(message: "wal-index header field is outside the unsigned 32-bit range"))
  }
  let flags = (if header.initialized { 1 } else { 0 })
    + (if header.big_endian_checksums { 256 } else { 0 })
    + encode_sz_page(header.page_size) * 65536
  let prefix = bytes.concat([
    le_bytes(header.version, 4),
    le_bytes(header.unused, 4),
    le_bytes(header.change_counter, 4),
    le_bytes(flags, 4),
    le_bytes(header.max_frame, 4),
    le_bytes(header.database_size, 4),
    le_bytes(header.frame_checksum.s1, 4),
    le_bytes(header.frame_checksum.s2, 4),
    header.salt,
  ])
  let sum = checksum(prefix, false, Checksum(s1: 0, s2: 0))?
  Ok(bytes.concat([prefix, le_bytes(sum.s1, 4), le_bytes(sum.s2, 4)]))
}

## Decodes and validates a 48-byte wal-index header copy.
export pure decode_index_header(data: Bytes) -> Result[WalIndexHeader, failure.DbError] {
  if data.len() < WAL_INDEX_HEADER_SIZE {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated wal-index header"))
  }
  let is_init = data.byte_at(12) ?? 0
  let big_end = data.byte_at(13) ?? 0
  if is_init == 0 {
    return Err(failure.DbError.Corrupt(page: 0, message: "wal-index header is not initialized"))
  }
  if is_init != 1 {
    return Err(failure.DbError.Corrupt(page: 0, message: f"invalid wal-index initialized flag {is_init}"))
  }
  if big_end > 1 {
    return Err(failure.DbError.Corrupt(page: 0, message: f"invalid wal-index checksum order flag {big_end}"))
  }
  let sz_page_raw = bytes.unpack_le(data, 2, 14) ?? 0
  let page_size = sz_page_raw.word_and(65024) + sz_page_raw.word_and(1) * 65536
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Corrupt(page: 0, message: f"invalid wal-index page size encoding {sz_page_raw}"))
  }
  let stored = Checksum(s1: read_word(data, 40, false), s2: read_word(data, 44, false))
  let computed = checksum(data[..40], false, Checksum(s1: 0, s2: 0))?
  if computed.s1 != stored.s1 or computed.s2 != stored.s2 {
    return Err(failure.DbError.Corrupt(page: 0, message: "wal-index header checksum mismatch"))
  }
  let version = read_word(data, 0, false)
  if version != WAL_INDEX_VERSION {
    return Err(failure.DbError.CantOpen(message: f"unsupported wal-index version {version}"))
  }
  Ok(WalIndexHeader(
    version: version,
    unused: read_word(data, 4, false),
    change_counter: read_word(data, 8, false),
    initialized: true,
    big_endian_checksums: big_end == 1,
    page_size: page_size,
    max_frame: read_word(data, 16, false),
    database_size: read_word(data, 20, false),
    frame_checksum: Checksum(s1: read_word(data, 24, false), s2: read_word(data, 28, false)),
    salt: data.slice(32, 8),
    checksum: stored,
  ))
}

## Encodes the 40-byte wal-index checkpoint info with zeroed reserved bytes.
export pure encode_checkpoint_info(info: WalIndexCkptInfo) -> Result[Bytes, failure.DbError] {
  if info.n_backfill < 0 or info.n_backfill > 4294967295 {
    return Err(failure.DbError.Range(message: "wal-index nBackfill is outside the unsigned 32-bit range"))
  }
  if info.read_marks.len() != WAL_READ_MARK_COUNT {
    return Err(failure.DbError.Range(message: f"wal-index read mark count {info.read_marks.len()} is not {WAL_READ_MARK_COUNT}"))
  }
  if info.n_backfill_attempted < 0 or info.n_backfill_attempted > 4294967295 {
    return Err(failure.DbError.Range(message: "wal-index nBackfillAttempted is outside the unsigned 32-bit range"))
  }
  var parts: List[Bytes] = [le_bytes(info.n_backfill, 4)]
  for mark in info.read_marks {
    if mark < 0 or mark > 4294967295 {
      return Err(failure.DbError.Range(message: "wal-index read mark is outside the unsigned 32-bit range"))
    }
    parts += [le_bytes(mark, 4)]
  }
  parts += [zero_bytes(8)]
  parts += [le_bytes(info.n_backfill_attempted, 4)]
  parts += [le_bytes(0, 4)]
  Ok(bytes.concat(parts))
}

## Decodes the 40-byte wal-index checkpoint info.
export pure decode_checkpoint_info(data: Bytes) -> Result[WalIndexCkptInfo, failure.DbError] {
  if data.len() < WAL_INDEX_CHECKPOINT_INFO_SIZE {
    return Err(failure.DbError.Corrupt(page: 0, message: "truncated wal-index checkpoint info"))
  }
  var marks: List[Int] = []
  for i in range(WAL_READ_MARK_COUNT) {
    marks += [read_word(data, 4 + i * 4, false)]
  }
  Ok(WalIndexCkptInfo(
    n_backfill: read_word(data, 0, false),
    read_marks: marks,
    n_backfill_attempted: read_word(data, 32, false),
  ))
}

pure page_size_is_valid(size: Int) -> Bool {
  size >= 512 and size <= 65536 and size.word_and(size - 1) == 0
}

pure checksum_in_range(sum: Checksum) -> Bool {
  sum.s1 >= 0 and sum.s1 <= 4294967295 and sum.s2 >= 0 and sum.s2 <= 4294967295
}

pure encode_sz_page(page_size: Int) -> Int {
  page_size.word_and(65024) + page_size.word_shr(16)
}

pure read_word(data: Bytes, offset: Int, big_endian: Bool) -> Int {
  if big_endian {
    bytes.unpack_be(data, 4, offset as UInt) ?? 0
  } else {
    bytes.unpack_le(data, 4, offset as UInt) ?? 0
  }
}

pure be_bytes(value: Int, width: Int) -> Bytes {
  var out: List[Int] = []
  var shift = (width - 1) * 8
  while shift >= 0 {
    out += [value.word_shr(shift).word_and(255)]
    shift -= 8
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}

pure le_bytes(value: Int, width: Int) -> Bytes {
  var out: List[Int] = []
  var shift = 0
  for i in range(width) {
    out += [value.word_shr(shift).word_and(255)]
    shift += 8
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}

pure zero_bytes(length: Int) -> Bytes {
  var out: List[Int] = []
  for i in range(length) {
    out += [0]
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}
