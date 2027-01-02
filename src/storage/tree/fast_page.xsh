##! Lazy b-tree page access and leaf page encoders for the hot point-read and insert paths.
##! read parses the page header and right child without materializing cells and exposes cell
##! pointers through cell_offset, which reads the pointer array directly on trusted internal
##! pages and uses the validated offset list on external pages; the cell accessors decode one
##! cell on demand with the checks and Corrupt messages of storage.codec.page.decode. The
##! update encoders write a leaf page image that appends the fresh cell below the content area
##! and records a replaced or removed cell as a freeblock, so an insert or delete does not
##! build typed cells, move existing cell bytes or re-encode through the generic page image
##! path; page 1 and irregular pages fall back to the canonical rebuild.
##! Trust boundary: a page with an in-memory overlay image was written by xsqlite in this
##! session and is trusted internal state, so read skips full page validation and cell
##! pointer bounds and the cell accessors keep only their local checks. A page without an
##! overlay image is read from the database file and is untrusted external input: read runs
##! storage.codec.page.decode over the whole image before returning the lazy page, so its
##! header, cell pointer array, cell geometry, freeblocks and fragments are validated before
##! the fast path trusts them; tree readers and writers additionally validate every cell
##! record and the page key or rowid order and parent bounds for external pages. Region
##! overlap, cross-page structure and pages no access path visits remain the domain of the
##! structure walks and integrity_check.

use src.contracts.failure
use src.contracts.page as page
use src.storage.codec.page as pagecodec
use src.storage.codec.varint
use src.storage.tree.source

## A b-tree page header and cell pointer offsets parsed without decoding cells.
export type RawPage = {
  kind: pagecodec.PageKind,
  image: Bytes,
  page_number: Int,
  usable_size: Int,
  lock: Int,
  content_start: Int,
  first_free: Int,
  fragments: Int,
  ncell: Int,
  ptr_start: Int,
  offsets: List[Int],
  offsets_sorted: Bool,
  has_offsets: Bool,
  right_child: Int?,
  internal: Bool,
}

## Returns the byte offset of cell index in raw: the prebuilt list for external pages, the validated pointer array for trusted internal pages.
export pure cell_offset(raw: RawPage, index: Int) -> Int {
  if raw.has_offsets { return raw.offsets[index] }
  let at = raw.ptr_start + index * 2
  (raw.image.byte_at(at) ?? 0) * 256 + (raw.image.byte_at(at + 1) ?? 0)
}

type Chunk = {length: Int, pieces: List[Bytes]}

pure zero_pad(count: Int) -> Bytes {
  if count == 1 { return b"\x00" }
  if count == 2 { return b"\x00\x00" }
  if count == 3 { return b"\x00\x00\x00" }
  b""
}

pure page_size_is_valid(size: Int) -> Bool {
  size == 512 or size == 1024 or size == 2048 or size == 4096 or size == 8192 or size == 16384 or size == 32768 or size == 65536
}

pure read_u32(data: Bytes, offset: Int) -> Int {
  let a = data.byte_at(offset) ?? 0
  let b = data.byte_at(offset + 1) ?? 0
  let c = data.byte_at(offset + 2) ?? 0
  let d = data.byte_at(offset + 3) ?? 0
  a * 16777216 + b * 65536 + c * 256 + d
}

pure be_u32(value: Int) -> Bytes {
  match bytes.from_ints([
    value.word_shr(24).word_and(255),
    value.word_shr(16).word_and(255),
    value.word_shr(8).word_and(255),
    value.word_and(255),
  ]) {
    Ok(buffer) => buffer,
    Err(_) => b"",
  }
}

pure varint_bytes(value: Int) -> Bytes {
  if value >= 0 and value < 128 {
    match bytes.from_ints([value]) {
      Ok(buffer) => return buffer,
      Err(_) => return b"",
    }
  }
  if value >= 0 and value < 16384 {
    match bytes.from_ints([128 + value.word_shr(7), value.word_and(127)]) {
      Ok(buffer) => return buffer,
      Err(_) => return b"",
    }
  }
  varint.encode(value)
}

pure validate_reference(reference: Int, page_number: Int, lock: Int, what: Str) -> Result[Unit, failure.DbError] {
  if reference == 0 {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"{what} page number is zero"))
  }
  if reference > 4294967295 {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"{what} page number exceeds 32 bits"))
  }
  if reference == page_number {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"{what} points to the page itself"))
  }
  if reference == lock {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"{what} is the lock-byte page"))
  }
  Ok(())
}

pure check_encode_reference(reference: Int, page_number: Int, lock: Int, what: Str) -> Result[Unit, failure.DbError] {
  if reference <= 0 or reference > 4294967295 {
    return Err(failure.DbError.Misuse(message: f"{what} page number is outside the unsigned 32-bit range"))
  }
  if reference == page_number {
    return Err(failure.DbError.Misuse(message: f"{what} points to the page being encoded"))
  }
  if reference == lock {
    return Err(failure.DbError.Misuse(message: f"{what} is the lock-byte page"))
  }
  Ok(())
}

pure decode_varint(image: Bytes, offset: Int, limit: Int, page_number: Int) -> Result[varint.DecodedVarint, failure.DbError] {
  if offset < 0 or offset >= limit {
    return Err(failure.DbError.Corrupt(page: page_number, message: "varint offset is outside the page"))
  }
  let first_var = image.byte_at(offset) ?? 0
  if first_var < 128 {
    return Ok(varint.DecodedVarint(value: first_var, next: offset + 1))
  }
  if offset + 1 < limit {
    let second_var = image.byte_at(offset + 1) ?? 0
    if second_var < 128 {
      return Ok(varint.DecodedVarint(value: first_var.word_and(127).word_shl(7).word_or(second_var), next: offset + 2))
    }
  }
  var acc = 0
  for i in range(9) {
    let pos = offset + i
    if pos >= limit {
      return Err(failure.DbError.Corrupt(page: page_number, message: "truncated varint in page cell"))
    }
    let byte = image.byte_at(pos) ?? 0
    if i == 8 {
      acc = acc.word_shl(8).word_or(byte)
      return Ok(varint.DecodedVarint(value: acc, next: pos + 1))
    }
    acc = acc.word_shl(7).word_or(byte.word_and(127))
    if byte.word_and(128) == 0 {
      return Ok(varint.DecodedVarint(value: acc, next: pos + 1))
    }
  }
  Err(failure.DbError.Corrupt(page: page_number, message: "truncated varint in page cell"))
}

## Local index payload bytes that fit on a page of the given usable size.
export pure index_local_len(usable: Int, payload_size: Int) -> Int {
  let max_local = ((usable - 12) * 64 / 255) - 23
  let min_local = ((usable - 12) * 32 / 255) - 23
  if payload_size <= max_local { return payload_size }
  let surplus = min_local + ((payload_size - min_local) % (usable - 4))
  if surplus <= max_local { surplus } else { min_local }
}

pure table_local_len(usable: Int, payload_size: Int) -> Int {
  let max_local = usable - 35
  let min_local = ((usable - 12) * 32 / 255) - 23
  if payload_size <= max_local { return payload_size }
  let surplus = min_local + ((payload_size - min_local) % (usable - 4))
  if surplus <= max_local { surplus } else { min_local }
}

## Returns the 100-byte database header prefix a page 1 write requires, or null for other pages.
export proc header_prefix(snapshot: page.Snapshot, number: Int) -> Result[Bytes?, failure.DbError] {
  if number != 1 {
    let none: Bytes? = null
    return Ok(none)
  }
  let head = source.read_page(snapshot, 1)?
  let prefix: Bytes? = head[..100]
  Ok(prefix)
}

## Parses a b-tree page header and its cell pointer offsets, validating geometry, header fields and cell pointer bounds; a page read from the database file is first fully validated by storage.codec.page.decode.
export proc read(snapshot: page.Snapshot, number: Int) -> Result[RawPage, failure.DbError] {
  let page_size = snapshot.format.page_size
  let usable_size = snapshot.format.usable_size
  var internal = false
  var image = b""
  match snapshot.overlay.get(f"{number}") {
    Ok(data) => {
      if snapshot.frames.len() > 0 {
        return Err(failure.DbError.Unsupported(feature: "WAL frames", message: "reading a snapshot with WAL frames is not supported"))
      }
      if number < 1 or number > snapshot.page_count {
        return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is outside 1..{snapshot.page_count}"))
      }
      if pagecodec.is_lock_byte_page(number, page_size) {
        return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is the lock-byte page"))
      }
      if data.len() != page_size {
        return Err(failure.DbError.Corrupt(page: number, message: f"overlay page {number} has {data.len()} bytes, expected {page_size}"))
      }
      image = data
      internal = true
    },
    Err(_) => {
      image = source.read_page(snapshot, number)?
    },
  }
  if !internal {
    let _ = pagecodec.decode(image, number, usable_size)?
  }
  if page_size != 512 and page_size != 1024 and page_size != 2048 and page_size != 4096 and page_size != 8192 and page_size != 16384 and page_size != 32768 and page_size != 65536 {
    return Err(failure.DbError.Corrupt(page: number, message: f"invalid page size {page_size}"))
  }
  if usable_size < 480 or usable_size > page_size or page_size - usable_size > 255 {
    return Err(failure.DbError.Corrupt(page: number, message: f"invalid usable size {usable_size} for page size {page_size}"))
  }
  let lock = 1073741824 / page_size + 1
  let hdr = if number == 1 { 100 } else { 0 }
  if hdr + 8 > usable_size {
    return Err(failure.DbError.Corrupt(page: number, message: "b-tree header exceeds usable size"))
  }
  let raw_type = image.byte_at(hdr) ?? 0
  let kind: pagecodec.PageKind = if raw_type == 2 {
    pagecodec.InteriorIndex
  } else if raw_type == 5 {
    pagecodec.InteriorTable
  } else if raw_type == 10 {
    pagecodec.LeafIndex
  } else if raw_type == 13 {
    pagecodec.LeafTable
  } else {
    return Err(failure.DbError.Corrupt(page: number, message: f"unknown b-tree page type {raw_type}"))
  }
  let interior = match kind {
    pagecodec.InteriorIndex => true,
    pagecodec.InteriorTable => true,
    pagecodec.LeafIndex => false,
    pagecodec.LeafTable => false,
  }
  let header_size = if interior { 12 } else { 8 }
  if hdr + header_size > usable_size {
    return Err(failure.DbError.Corrupt(page: number, message: "b-tree header exceeds usable size"))
  }
  let first_free = (image.byte_at(hdr + 1) ?? 0) * 256 + (image.byte_at(hdr + 2) ?? 0)
  let ncell = (image.byte_at(hdr + 3) ?? 0) * 256 + (image.byte_at(hdr + 4) ?? 0)
  let content_raw = (image.byte_at(hdr + 5) ?? 0) * 256 + (image.byte_at(hdr + 6) ?? 0)
  let content_start = if content_raw == 0 { 65536 } else { content_raw }
  let fragments = image.byte_at(hdr + 7) ?? 0
  let ptr_start = hdr + header_size
  if ncell > (usable_size - ptr_start) / 2 {
    return Err(failure.DbError.Corrupt(page: number, message: f"cell pointer array count {ncell} exceeds usable page"))
  }
  let ptr_end = ptr_start + ncell * 2
  if content_start < ptr_end or content_start > usable_size {
    return Err(failure.DbError.Corrupt(page: number, message: f"cell content offset {content_start} is outside the b-tree area"))
  }
  if fragments > 60 {
    return Err(failure.DbError.Corrupt(page: number, message: f"fragmented byte count {fragments} exceeds 60"))
  }
  var right_child: Int? = null
  if interior {
    let raw_right = read_u32(image, hdr + 8)
    if raw_right == 0 {
      return Err(failure.DbError.Corrupt(page: number, message: "interior right child page number is zero"))
    }
    if raw_right == number {
      return Err(failure.DbError.Corrupt(page: number, message: "interior right child points to the page itself"))
    }
    if raw_right == lock {
      return Err(failure.DbError.Corrupt(page: number, message: "interior right child is the lock-byte page"))
    }
    right_child = raw_right
  }
  var free_cur = first_free
  var free_prev = 0
  var free_steps = 0
  while free_cur != 0 {
    free_steps += 1
    if free_steps > 16384 {
      return Err(failure.DbError.Corrupt(page: number, message: "freeblock chain exceeds page capacity"))
    }
    if free_cur < content_start or free_cur > usable_size - 4 {
      return Err(failure.DbError.Corrupt(page: number, message: f"freeblock offset {free_cur} is outside the cell content area"))
    }
    if free_cur <= free_prev {
      return Err(failure.DbError.Corrupt(page: number, message: "freeblock chain is not strictly increasing"))
    }
    let next_free = (image.byte_at(free_cur) ?? 0) * 256 + (image.byte_at(free_cur + 1) ?? 0)
    let size = (image.byte_at(free_cur + 2) ?? 0) * 256 + (image.byte_at(free_cur + 3) ?? 0)
    if size < 4 {
      return Err(failure.DbError.Corrupt(page: number, message: f"freeblock size {size} is smaller than four bytes"))
    }
    if size > usable_size - free_cur {
      return Err(failure.DbError.Corrupt(page: number, message: f"freeblock at {free_cur} exceeds usable page"))
    }
    if next_free != 0 {
      if next_free <= free_cur {
        return Err(failure.DbError.Corrupt(page: number, message: "freeblock chain is not strictly increasing"))
      }
      if next_free < content_start or next_free > usable_size - 4 {
        return Err(failure.DbError.Corrupt(page: number, message: f"freeblock offset {next_free} is outside the cell content area"))
      }
    }
    free_prev = free_cur
    free_cur = next_free
  }
  var offsets: List[Int] = []
  var offsets_sorted = true
  if !internal {
    var prev_offset = 0
    for i in range(ncell) {
      let at = ptr_start + i * 2
      let cell_offset = (image.byte_at(at) ?? 0) * 256 + (image.byte_at(at + 1) ?? 0)
      if cell_offset < content_start or cell_offset >= usable_size {
        return Err(failure.DbError.Corrupt(page: number, message: f"cell {i} offset {cell_offset} is outside the cell content area"))
      }
      if i > 0 and cell_offset <= prev_offset { offsets_sorted = false }
      prev_offset = cell_offset
      offsets += [cell_offset]
    }
  }
  Ok(RawPage(kind: kind, image: image, page_number: number, usable_size: usable_size, lock: lock, content_start: content_start, first_free: first_free, fragments: fragments, ncell: ncell, ptr_start: ptr_start, offsets: offsets, offsets_sorted: offsets_sorted, has_offsets: !internal, right_child: right_child, internal: internal))
}

## Decodes one index leaf cell from a parsed page.
export proc index_leaf_cell(raw: RawPage, index: Int) -> Result[pagecodec.IndexLeafCell, failure.DbError] {
  let off = cell_offset(raw, index)
  if off < 0 or off >= raw.usable_size {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
  }
  let b0 = raw.image.byte_at(off) ?? 0
  var payload_size = 0
  var body_start = 0
  if b0 < 128 {
    payload_size = b0
    body_start = off + 1
  } else {
    let decoded = decode_varint(raw.image, off, raw.usable_size, raw.page_number)?
    payload_size = decoded.value
    body_start = decoded.next
  }
  if payload_size < 0 {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "negative payload size in index leaf cell"))
  }
  let local = index_local_len(raw.usable_size, payload_size)
  if local < 0 or local > raw.usable_size or body_start > raw.usable_size - local {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index leaf cell payload exceeds the page"))
  }
  let body_end = body_start + local
  var overflow: Int? = null
  if local < payload_size {
    if body_end > raw.usable_size - 4 {
      return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index leaf overflow link exceeds the page"))
    }
    let next_page = read_u32(raw.image, body_end)
    validate_reference(next_page, raw.page_number, raw.lock, "index leaf overflow")?
    overflow = next_page
  }
  Ok(pagecodec.IndexLeafCell(payload_size: payload_size, local_payload: raw.image[body_start..body_end], overflow_page: overflow))
}

## Decodes one index interior cell from a parsed page.
export proc index_interior_cell(raw: RawPage, index: Int) -> Result[pagecodec.IndexInteriorCell, failure.DbError] {
  let off = cell_offset(raw, index)
  if off > raw.usable_size - 4 {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index interior cell header exceeds the page"))
  }
  let left_child = read_u32(raw.image, off)
  validate_reference(left_child, raw.page_number, raw.lock, "index interior left child")?
  let at = off + 4
  if at < 0 or at >= raw.usable_size {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
  }
  let b0 = raw.image.byte_at(at) ?? 0
  var payload_size = 0
  var body_start = 0
  if b0 < 128 {
    payload_size = b0
    body_start = at + 1
  } else {
    let decoded = decode_varint(raw.image, at, raw.usable_size, raw.page_number)?
    payload_size = decoded.value
    body_start = decoded.next
  }
  if payload_size < 0 {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "negative payload size in index interior cell"))
  }
  let local = index_local_len(raw.usable_size, payload_size)
  if local < 0 or local > raw.usable_size or body_start > raw.usable_size - local {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index interior cell payload exceeds the page"))
  }
  let body_end = body_start + local
  var overflow: Int? = null
  if local < payload_size {
    if body_end > raw.usable_size - 4 {
      return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index interior overflow link exceeds the page"))
    }
    let next_page = read_u32(raw.image, body_end)
    validate_reference(next_page, raw.page_number, raw.lock, "index interior overflow")?
    overflow = next_page
  }
  Ok(pagecodec.IndexInteriorCell(left_child: left_child, payload_size: payload_size, local_payload: raw.image[body_start..body_end], overflow_page: overflow))
}

## Decodes one table leaf cell from a parsed page.
export proc table_leaf_cell(raw: RawPage, index: Int) -> Result[pagecodec.TableLeafCell, failure.DbError> {
  let off = cell_offset(raw, index)
  let usable = raw.usable_size
  if off < 0 or off >= usable {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
  }
  let image = raw.image
  let b0 = image.byte_at(off) ?? 0
  var payload_size = 0
  var at = 0
  if b0 < 128 {
    payload_size = b0
    at = off + 1
  } else {
    let decoded = decode_varint(image, off, usable, raw.page_number)?
    payload_size = decoded.value
    at = decoded.next
  }
  if payload_size < 0 {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "negative payload size in table leaf cell"))
  }
  if at < 0 or at >= usable {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
  }
  let r0 = image.byte_at(at) ?? 0
  var rowid = 0
  var body_start = 0
  if r0 < 128 {
    rowid = r0
    body_start = at + 1
  } else if at + 1 < usable and (image.byte_at(at + 1) ?? 0) < 128 {
    rowid = r0.word_and(127).word_shl(7).word_or(image.byte_at(at + 1) ?? 0)
    body_start = at + 2
  } else {
    let decoded_rowid = decode_varint(image, at, usable, raw.page_number)?
    rowid = decoded_rowid.value
    body_start = decoded_rowid.next
  }
  var local = payload_size
  if payload_size > usable - 35 {
    local = table_local_len(usable, payload_size)
  }
  if local < 0 or local > usable or body_start > usable - local {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "table leaf cell payload exceeds the page"))
  }
  let body_end = body_start + local
  var overflow: Int? = null
  if local < payload_size {
    if body_end > usable - 4 {
      return Err(failure.DbError.Corrupt(page: raw.page_number, message: "table leaf overflow link exceeds the page"))
    }
    let next_page = read_u32(image, body_end)
    validate_reference(next_page, raw.page_number, raw.lock, "table leaf overflow")?
    overflow = next_page
  }
  Ok(pagecodec.TableLeafCell(rowid: rowid, payload_size: payload_size, local_payload: image[body_start..body_end], overflow_page: overflow))
}

## Decodes only the rowid of one table leaf cell, without its payload slice.
export proc table_leaf_rowid(raw: RawPage, index: Int) -> Result[Int, failure.DbError] {
  let image = raw.image
  let usable = raw.usable_size
  let off = if raw.has_offsets {
    raw.offsets[index]
  } else {
    let ptr = raw.ptr_start + index * 2
    (image.byte_at(ptr) ?? 0) * 256 + (image.byte_at(ptr + 1) ?? 0)
  }
  if off < 0 or off >= usable {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
  }
  let b0 = image.byte_at(off) ?? 0
  var at = 0
  if b0 < 128 {
    at = off + 1
  } else {
    let decoded = decode_varint(image, off, usable, raw.page_number)?
    if decoded.value < 0 {
      return Err(failure.DbError.Corrupt(page: raw.page_number, message: "negative payload size in table leaf cell"))
    }
    at = decoded.next
  }
  if at < 0 or at >= usable {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
  }
  let r0 = image.byte_at(at) ?? 0
  if r0 < 128 { return r0 }
  if at + 1 < usable {
    let r1 = image.byte_at(at + 1) ?? 0
    if r1 < 128 { return r0.word_and(127).word_shl(7).word_or(r1) }
  }
  let decoded_rowid = decode_varint(image, at, usable, raw.page_number)?
  decoded_rowid.value
}

## Decodes one table interior cell from a parsed page.
export proc table_interior_cell(raw: RawPage, index: Int) -> Result[pagecodec.TableInteriorCell, failure.DbError] {
  let off = cell_offset(raw, index)
  if off > raw.usable_size - 4 {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "table interior cell header exceeds the page"))
  }
  let left_child = read_u32(raw.image, off)
  validate_reference(left_child, raw.page_number, raw.lock, "table interior left child")?
  let at = off + 4
  if at < 0 or at >= raw.usable_size {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
  }
  let b0 = raw.image.byte_at(at) ?? 0
  if b0 < 128 {
    return Ok(pagecodec.TableInteriorCell(left_child: left_child, key: b0))
  }
  let decoded = decode_varint(raw.image, at, raw.usable_size, raw.page_number)?
  Ok(pagecodec.TableInteriorCell(left_child: left_child, key: decoded.value))
}

pure assemble_leaf_image(header_prefix: Bytes?, page_number: Int, page_size: Int, usable_size: Int, hdr: Int, kind_byte: Int, ncell: Int, chunks: List[Chunk]) -> Result[Bytes?, failure.DbError] {
  let lock = 1073741824 / page_size + 1
  if page_number == lock {
    return Err(failure.DbError.Unsupported(feature: "lock-byte page", message: f"page {page_number} is the lock-byte page"))
  }
  if page_number == 1 {
    if header_prefix == null {
      return Err(failure.DbError.Corrupt(page: 1, message: "page 1 encoding requires a 100-byte database header prefix"))
    }
    if (header_prefix ?? b"").len() != 100 {
      return Err(failure.DbError.Corrupt(page: 1, message: f"database header prefix has length {(header_prefix ?? b"").len()}, expected 100"))
    }
  } else if header_prefix != null {
    return Err(failure.DbError.Misuse(message: "database header prefix applies only to page 1"))
  }
  let header_size = 8
  let ptr_start = hdr + header_size
  let ptr_end = ptr_start + ncell * 2
  if ptr_end > usable_size {
    return Ok(null)
  }
  var total = 0
  for chunk in chunks { total += chunk.length }
  let content_start = usable_size - total
  if content_start < ptr_end {
    return Ok(null)
  }
  let content_raw = if content_start == 65536 { 0 } else { content_start }
  var head: List[Int] = []
  var fill = 0
  while fill < ptr_end {
    head += [0]
    fill += 1
  }
  if page_number == 1 {
    let prefix = header_prefix ?? b""
    var i = 0
    while i < 100 {
      head[i] = prefix.byte_at(i) ?? 0
      i += 1
    }
  }
  head[hdr] = kind_byte
  head[hdr + 3] = ncell.word_shr(8).word_and(255)
  head[hdr + 4] = ncell.word_and(255)
  head[hdr + 5] = content_raw.word_shr(8).word_and(255)
  head[hdr + 6] = content_raw.word_and(255)
  var position = content_start
  var cell_index = 0
  while cell_index < ncell {
    if position > 65535 {
      return Ok(null)
    }
    head[ptr_start + cell_index * 2] = position.word_shr(8).word_and(255)
    head[ptr_start + cell_index * 2 + 1] = position.word_and(255)
    position += chunks[cell_index].length
    cell_index += 1
  }
  let head_bytes = match bytes.from_ints(head) {
    Ok(buffer) => buffer,
    Err(error) => { return Err(failure.DbError.Misuse(message: error.message)) },
  }
  var pieces: List[Bytes] = [head_bytes]
  let gap = content_start - ptr_end
  if gap > 0 {
    match bytes.zero(gap) {
      Ok(data) => { pieces += [data] },
      Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
    }
  }
  for chunk in chunks {
    for piece in chunk.pieces { pieces += [piece] }
  }
  let reserved = page_size - usable_size
  if reserved > 0 {
    match bytes.zero(reserved) {
      Ok(data) => { pieces += [data] },
      Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
    }
  }
  Ok(bytes.concat(pieces))
}


proc rebuild_index_leaf_updated(raw: RawPage, page_number: Int, page_size: Int, usable_size: Int, header_prefix: Bytes?, position: Int, replacing: Bool, fresh_payload_size: Int, fresh_local: Bytes, fresh_overflow: Int?) -> Result[Bytes?, failure.DbError] {
  if page_number < 1 {
    return Err(failure.DbError.Range(message: "page number must be positive"))
  }
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"invalid page size {page_size}"))
  }
  let lock = 1073741824 / page_size + 1
  let hdr = pagecodec.header_offset(page_number)
  let old_count = raw.ncell
  let ncell = if replacing { old_count } else { old_count + 1 }
  var chunks: List[Chunk] = []
  for out_i in range(ncell) {
    if out_i == position {
      if fresh_payload_size < 0 {
        return Err(failure.DbError.Misuse(message: "negative payload size"))
      }
      let vbytes = varint_bytes(fresh_payload_size)
      var raw_len = vbytes.len() + fresh_local.len()
      var pieces: List[Bytes] = [vbytes, fresh_local]
      if fresh_local.len() < fresh_payload_size or fresh_overflow != null {
        if fresh_local.len() < fresh_payload_size {
          if fresh_overflow == null {
            return Err(failure.DbError.Misuse(message: "index leaf cell needs an overflow page number"))
          }
          let page_ref = fresh_overflow ?? 0
          check_encode_reference(page_ref, page_number, lock, "index leaf overflow")?
          pieces += [be_u32(page_ref)]
          raw_len += 4
        } else {
          return Err(failure.DbError.Misuse(message: "index leaf cell has an overflow page number for a local payload"))
        }
      }
      let pad = if raw_len < 4 { 4 - raw_len } else { 0 }
      if pad > 0 {
        pieces += [zero_pad(pad)]
        raw_len = 4
      }
      chunks += [Chunk(length: raw_len, pieces: pieces)]
    } else {
      let old_i = if replacing or out_i < position { out_i } else { out_i - 1 }
      let off = cell_offset(raw, old_i)
      if off < 0 or off >= raw.usable_size {
        return Err(failure.DbError.Corrupt(page: page_number, message: "varint offset is outside the page"))
      }
      let b0 = raw.image.byte_at(off) ?? 0
      var payload_size = 0
      var body_start = 0
      if b0 < 128 {
        payload_size = b0
        body_start = off + 1
      } else {
        let decoded = decode_varint(raw.image, off, raw.usable_size, raw.page_number)?
        payload_size = decoded.value
        body_start = decoded.next
      }
      if payload_size < 0 {
        return Err(failure.DbError.Corrupt(page: raw.page_number, message: "negative payload size in index leaf cell"))
      }
      let local = index_local_len(raw.usable_size, payload_size)
      if local < 0 or local > raw.usable_size or body_start > raw.usable_size - local {
        return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index leaf cell payload exceeds the page"))
      }
      let body_end = body_start + local
      var overflow_page = 0
      if local < payload_size {
        if body_end > raw.usable_size - 4 {
          return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index leaf overflow link exceeds the page"))
        }
        overflow_page = read_u32(raw.image, body_end)
        validate_reference(overflow_page, raw.page_number, raw.lock, "index leaf overflow")?
      }
      let vbytes = varint_bytes(payload_size)
      var raw_len = vbytes.len() + local
      var pieces: List[Bytes] = [vbytes, raw.image[body_start..body_end]]
      if local < payload_size {
        pieces += [be_u32(overflow_page)]
        raw_len += 4
      }
      let pad = if raw_len < 4 { 4 - raw_len } else { 0 }
      if pad > 0 {
        pieces += [zero_pad(pad)]
        raw_len = 4
      }
      chunks += [Chunk(length: raw_len, pieces: pieces)]
    }
  }
  assemble_leaf_image(header_prefix, page_number, page_size, usable_size, hdr, 10, ncell, chunks)
}

proc rebuild_table_leaf_updated(raw: RawPage, page_number: Int, page_size: Int, usable_size: Int, header_prefix: Bytes?, position: Int, replacing: Bool, fresh_rowid: Int, fresh_payload_size: Int, fresh_local: Bytes, fresh_overflow: Int?) -> Result[Bytes?, failure.DbError] {
  if page_number < 1 {
    return Err(failure.DbError.Range(message: "page number must be positive"))
  }
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"invalid page size {page_size}"))
  }
  let lock = 1073741824 / page_size + 1
  let hdr = pagecodec.header_offset(page_number)
  let old_count = raw.ncell
  let ncell = if replacing { old_count } else { old_count + 1 }
  var chunks: List[Chunk] = []
  for out_i in range(ncell) {
    if out_i == position {
      if fresh_payload_size < 0 {
        return Err(failure.DbError.Misuse(message: "negative payload size"))
      }
      let vpayload = varint_bytes(fresh_payload_size)
      let vrowid = varint_bytes(fresh_rowid)
      var raw_len = vpayload.len() + vrowid.len() + fresh_local.len()
      var pieces: List[Bytes] = [vpayload, vrowid, fresh_local]
      if fresh_local.len() < fresh_payload_size or fresh_overflow != null {
        if fresh_local.len() < fresh_payload_size {
          if fresh_overflow == null {
            return Err(failure.DbError.Misuse(message: "table leaf cell needs an overflow page number"))
          }
          let page_ref = fresh_overflow ?? 0
          check_encode_reference(page_ref, page_number, lock, "table leaf overflow")?
          pieces += [be_u32(page_ref)]
          raw_len += 4
        } else {
          return Err(failure.DbError.Misuse(message: "table leaf cell has an overflow page number for a local payload"))
        }
      }
      let pad = if raw_len < 4 { 4 - raw_len } else { 0 }
      if pad > 0 {
        pieces += [zero_pad(pad)]
        raw_len = 4
      }
      chunks += [Chunk(length: raw_len, pieces: pieces)]
    } else {
      let old_i = if replacing or out_i < position { out_i } else { out_i - 1 }
      let off = cell_offset(raw, old_i)
      if off < 0 or off >= raw.usable_size {
        return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
      }
      let b0 = raw.image.byte_at(off) ?? 0
      var payload_size = 0
      var at = 0
      if b0 < 128 {
        payload_size = b0
        at = off + 1
      } else {
        let decoded = decode_varint(raw.image, off, raw.usable_size, raw.page_number)?
        payload_size = decoded.value
        at = decoded.next
      }
      if payload_size < 0 {
        return Err(failure.DbError.Corrupt(page: raw.page_number, message: "negative payload size in table leaf cell"))
      }
      if at < 0 or at >= raw.usable_size {
        return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
      }
      let r0 = raw.image.byte_at(at) ?? 0
      var rowid = 0
      var body_start = 0
      if r0 < 128 {
        rowid = r0
        body_start = at + 1
      } else {
        let decoded_rowid = decode_varint(raw.image, at, raw.usable_size, raw.page_number)?
        rowid = decoded_rowid.value
        body_start = decoded_rowid.next
      }
      let local = table_local_len(raw.usable_size, payload_size)
      if local < 0 or local > raw.usable_size or body_start > raw.usable_size - local {
        return Err(failure.DbError.Corrupt(page: raw.page_number, message: "table leaf cell payload exceeds the page"))
      }
      let body_end = body_start + local
      var overflow_page = 0
      if local < payload_size {
        if body_end > raw.usable_size - 4 {
          return Err(failure.DbError.Corrupt(page: raw.page_number, message: "table leaf overflow link exceeds the page"))
        }
        overflow_page = read_u32(raw.image, body_end)
        validate_reference(overflow_page, raw.page_number, raw.lock, "table leaf overflow")?
      }
      let vpayload = varint_bytes(payload_size)
      let vrowid = varint_bytes(rowid)
      var raw_len = vpayload.len() + vrowid.len() + local
      var pieces: List[Bytes] = [vpayload, vrowid, raw.image[body_start..body_end]]
      if local < payload_size {
        pieces += [be_u32(overflow_page)]
        raw_len += 4
      }
      let pad = if raw_len < 4 { 4 - raw_len } else { 0 }
      if pad > 0 {
        pieces += [zero_pad(pad)]
        raw_len = 4
      }
      chunks += [Chunk(length: raw_len, pieces: pieces)]
    }
  }
  assemble_leaf_image(header_prefix, page_number, page_size, usable_size, hdr, 13, ncell, chunks)
}

type PageEdit = {at: Int, bytes: Bytes}
type FreeAdd = {first_free: Int, edits: List[PageEdit]}

pure be_u16(value: Int) -> Bytes {
  match bytes.from_ints([value.word_shr(8).word_and(255), value.word_and(255)]) {
    Ok(buffer) => buffer,
    Err(_) => b"",
  }
}

pure read_u16(data: Bytes, at: Int) -> Int {
  (data.byte_at(at) ?? 0) * 256 + (data.byte_at(at + 1) ?? 0)
}

pure freeblock_bytes(next: Int, size: Int) -> Bytes {
  match bytes.from_ints([next.word_shr(8).word_and(255), next.word_and(255), size.word_shr(8).word_and(255), size.word_and(255)]) {
    Ok(buffer) => buffer,
    Err(_) => b"",
  }
}

pure leaf_header(kind_byte: Int, first_free: Int, ncell: Int, content_start: Int, fragments: Int) -> Result[Bytes, failure.DbError] {
  let content_raw = if content_start == 65536 { 0 } else { content_start }
  match bytes.from_ints([kind_byte, first_free.word_shr(8).word_and(255), first_free.word_and(255), ncell.word_shr(8).word_and(255), ncell.word_and(255), content_raw.word_shr(8).word_and(255), content_raw.word_and(255), fragments]) {
    Ok(buffer) => Ok(buffer),
    Err(error) => Err(failure.DbError.Misuse(message: error.message)),
  }
}

pure sorted_edits(edits_in: List[PageEdit]) -> List[PageEdit] {
  var out: List[PageEdit] = []
  for item in edits_in {
    var placed = false
    var next: List[PageEdit] = []
    for existing in out {
      if !placed and item.at < existing.at {
        next += [item]
        placed = true
      }
      next += [existing]
    }
    if !placed { next += [item] }
    out = next
  }
  out
}

pure apply_edits(image: Bytes, start: Int, end: Int, edits_in: List[PageEdit]) -> List[Bytes] {
  var pieces: List[Bytes] = []
  var cursor = start
  for item in sorted_edits(edits_in) {
    let edit_end = item.at + item.bytes.len()
    if item.at < cursor or edit_end > end { continue }
    if item.at > cursor { pieces += [image[cursor..item.at]] }
    pieces += [item.bytes]
    cursor = edit_end
  }
  if cursor < end { pieces += [image[cursor..end]] }
  pieces
}

proc add_freeblock(image: Bytes, usable_size: Int, first_free: Int, hole_off: Int, hole_size: Int) -> Result[FreeAdd?, failure.DbError] {
  let none: FreeAdd? = null
  if hole_size < 4 or hole_size > 65535 or hole_off < 0 or hole_off > usable_size - hole_size { return Ok(none) }
  var edits: List[PageEdit] = []
  var first = first_free
  var prev = 0
  var prev_size = 0
  var cur = first_free
  var steps = 0
  loop {
    if cur == 0 {
      if prev != 0 and prev + prev_size == hole_off {
        if prev_size + hole_size > 65535 { return Ok(none) }
        edits += [PageEdit(at: prev + 2, bytes: be_u16(prev_size + hole_size))]
        let merged: FreeAdd? = FreeAdd(first_free: first, edits: edits)
        return Ok(merged)
      }
      if prev == 0 {
        first = hole_off
      } else {
        edits += [PageEdit(at: prev, bytes: be_u16(hole_off))]
      }
      edits += [PageEdit(at: hole_off, bytes: freeblock_bytes(0, hole_size))]
      let out: FreeAdd? = FreeAdd(first_free: first, edits: edits)
      return Ok(out)
    }
    steps += 1
    if steps > 16384 { return Ok(none) }
    if cur < 4 or cur > usable_size - 4 { return Ok(none) }
    let next = read_u16(image, cur)
    let size = read_u16(image, cur + 2)
    if size < 4 or size > usable_size - cur { return Ok(none) }
    if hole_off < cur {
      if hole_off + hole_size > cur { return Ok(none) }
      let before_merges = prev != 0 and prev + prev_size == hole_off
      let after_merges = hole_off + hole_size == cur
      if before_merges and after_merges {
        if prev_size + hole_size + size > 65535 { return Ok(none) }
        edits += [PageEdit(at: prev, bytes: freeblock_bytes(next, prev_size + hole_size + size))]
        let both: FreeAdd? = FreeAdd(first_free: first, edits: edits)
        return Ok(both)
      }
      if before_merges {
        if prev_size + hole_size > 65535 { return Ok(none) }
        edits += [PageEdit(at: prev + 2, bytes: be_u16(prev_size + hole_size))]
        let grew: FreeAdd? = FreeAdd(first_free: first, edits: edits)
        return Ok(grew)
      }
      if prev == 0 {
        first = hole_off
      } else {
        edits += [PageEdit(at: prev, bytes: be_u16(hole_off))]
      }
      if after_merges {
        if hole_size + size > 65535 { return Ok(none) }
        edits += [PageEdit(at: hole_off, bytes: freeblock_bytes(next, hole_size + size))]
      } else {
        edits += [PageEdit(at: hole_off, bytes: freeblock_bytes(cur, hole_size))]
      }
      let out: FreeAdd? = FreeAdd(first_free: first, edits: edits)
      return Ok(out)
    }
    if cur + size > hole_off { return Ok(none) }
    if next != 0 and (next <= cur or next > usable_size - 4) { return Ok(none) }
    prev = cur
    prev_size = size
    cur = next
  }
  Ok(none)
}

proc index_cell_span(raw: RawPage, off: Int) -> Result[Int, failure.DbError] {
  if off < 0 or off >= raw.usable_size { return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page")) }
  let b0 = raw.image.byte_at(off) ?? 0
  var payload_size = 0
  var vlen = 1
  if b0 < 128 {
    payload_size = b0
  } else {
    let decoded = decode_varint(raw.image, off, raw.usable_size, raw.page_number)?
    payload_size = decoded.value
    vlen = decoded.next - off
  }
  if payload_size < 0 { return Err(failure.DbError.Corrupt(page: raw.page_number, message: "negative payload size in index leaf cell")) }
  let local = index_local_len(raw.usable_size, payload_size)
  var raw_len = vlen + local
  if local < payload_size { raw_len += 4 }
  if raw_len < 4 { raw_len = 4 }
  Ok(raw_len)
}

proc table_cell_span(raw: RawPage, off: Int) -> Result[Int, failure.DbError] {
  if off < 0 or off >= raw.usable_size { return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page")) }
  let b0 = raw.image.byte_at(off) ?? 0
  var payload_size = 0
  var at = 0
  if b0 < 128 {
    payload_size = b0
    at = off + 1
  } else {
    let decoded = decode_varint(raw.image, off, raw.usable_size, raw.page_number)?
    payload_size = decoded.value
    at = decoded.next
  }
  if payload_size < 0 { return Err(failure.DbError.Corrupt(page: raw.page_number, message: "negative payload size in table leaf cell")) }
  if at < 0 or at >= raw.usable_size { return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page")) }
  let r0 = raw.image.byte_at(at) ?? 0
  var rowid_len = 0
  if r0 < 128 {
    rowid_len = 1
  } else if at + 1 < raw.usable_size and (raw.image.byte_at(at + 1) ?? 0) < 128 {
    rowid_len = 2
  } else {
    let decoded_rowid = decode_varint(raw.image, at, raw.usable_size, raw.page_number)?
    rowid_len = decoded_rowid.next - at
  }
  let local = if payload_size > raw.usable_size - 35 { table_local_len(raw.usable_size, payload_size) } else { payload_size }
  var payload_vlen = 1
  if b0 >= 128 {
    let again = decode_varint(raw.image, off, raw.usable_size, raw.page_number)?
    payload_vlen = again.next - off
  }
  var raw_len = payload_vlen + rowid_len + local
  if local < payload_size { raw_len += 4 }
  if raw_len < 4 { raw_len = 4 }
  Ok(raw_len)
}

proc index_leaf_fresh(fresh_payload_size: Int, fresh_local: Bytes, fresh_overflow: Int?, page_number: Int, lock: Int) -> Result[Bytes?, failure.DbError] {
  let none: Bytes? = null
  if fresh_payload_size < 0 { return Ok(none) }
  let vp = varint_bytes(fresh_payload_size)
  var fresh_len = vp.len() + fresh_local.len()
  var pieces: List[Bytes] = [vp, fresh_local]
  if fresh_local.len() < fresh_payload_size or fresh_overflow != null {
    if fresh_local.len() < fresh_payload_size {
      if fresh_overflow == null { return Ok(none) }
      let page_ref = fresh_overflow ?? 0
      check_encode_reference(page_ref, page_number, lock, "index leaf overflow")?
      pieces += [be_u32(page_ref)]
      fresh_len += 4
    } else {
      return Ok(none)
    }
  }
  if fresh_len < 4 {
    pieces += [zero_pad(4 - fresh_len)]
  }
  Ok(bytes.concat(pieces))
}

proc table_leaf_fresh(rowid: Int, fresh_payload_size: Int, fresh_local: Bytes, fresh_overflow: Int?, page_number: Int, lock: Int) -> Result[Bytes?, failure.DbError] {
  let none: Bytes? = null
  if fresh_payload_size < 0 { return Ok(none) }
  let vpayload = varint_bytes(fresh_payload_size)
  let vrowid = varint_bytes(rowid)
  var fresh_len = vpayload.len() + vrowid.len() + fresh_local.len()
  var pieces: List[Bytes] = [vpayload, vrowid, fresh_local]
  if fresh_local.len() < fresh_payload_size or fresh_overflow != null {
    if fresh_local.len() < fresh_payload_size {
      if fresh_overflow == null { return Ok(none) }
      let page_ref = fresh_overflow ?? 0
      check_encode_reference(page_ref, page_number, lock, "table leaf overflow")?
      pieces += [be_u32(page_ref)]
      fresh_len += 4
    } else {
      return Ok(none)
    }
  }
  if fresh_len < 4 {
    pieces += [zero_pad(4 - fresh_len)]
  }
  Ok(bytes.concat(pieces))
}

proc fast_index_leaf_updated(raw: RawPage, page_number: Int, page_size: Int, usable_size: Int, position: Int, replacing: Bool, fresh_payload_size: Int, fresh_local: Bytes, fresh_overflow: Int?) -> Result[Bytes?, failure.DbError] {
  let none: Bytes? = null
  let lock = 1073741824 / page_size + 1
  if page_number == lock { return Ok(none) }
  let old_count = raw.ncell
  if replacing and (position < 0 or position >= old_count) { return Ok(none) }
  if !replacing and (position < 0 or position > old_count) { return Ok(none) }
  let fresh_opt = index_leaf_fresh(fresh_payload_size, fresh_local, fresh_overflow, page_number, lock)?
  if fresh_opt == null { return Ok(none) }
  let fresh_bytes = fresh_opt ?? b""
  let fresh_len = fresh_bytes.len()
  var edits: List[PageEdit] = []
  var first_free = raw.first_free
  if replacing {
    let old_off = cell_offset(raw, position)
    let old_len = index_cell_span(raw, old_off)?
    if old_len < 4 or old_off < 0 or old_off + old_len > usable_size { return Ok(none) }
    if old_len == fresh_len {
      var pieces: List[Bytes] = []
      if old_off > 0 { pieces += [raw.image[..old_off]] }
      pieces += [fresh_bytes]
      if old_off + old_len < usable_size { pieces += [raw.image[old_off + old_len..usable_size]] }
      let reserved = page_size - usable_size
      if reserved > 0 {
        match bytes.zero(reserved) {
          Ok(data) => { pieces += [data] },
          Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
        }
      }
      return Ok(bytes.concat(pieces))
    }
    let added = add_freeblock(raw.image, usable_size, raw.first_free, old_off, old_len)?
    if added == null { return Ok(none) }
    let info = added ?? FreeAdd(first_free: raw.first_free, edits: [])
    first_free = info.first_free
    edits = info.edits
  }
  let old_cs = raw.content_start
  let new_cs = old_cs - fresh_len
  let ncell = if replacing { old_count } else { old_count + 1 }
  let ptr_end = 8 + ncell * 2
  if new_cs < ptr_end or new_cs < 0 { return Ok(none) }
  let header_bytes = leaf_header(10, first_free, ncell, new_cs, raw.fragments)?
  var pieces: List[Bytes] = [header_bytes]
  if position > 0 { pieces += [raw.image[8..8 + position * 2]] }
  pieces += [be_u16(new_cs)]
  if replacing {
    if position + 1 < old_count { pieces += [raw.image[8 + (position + 1) * 2 .. 8 + old_count * 2]] }
  } else if position < old_count {
    pieces += [raw.image[8 + position * 2 .. 8 + old_count * 2]]
  }
  let gap = new_cs - ptr_end
  if gap > 0 {
    match bytes.zero(gap) {
      Ok(data) => { pieces += [data] },
      Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
    }
  }
  pieces += [fresh_bytes]
  if old_cs < usable_size {
    for piece in apply_edits(raw.image, old_cs, usable_size, edits) { pieces += [piece] }
  }
  let reserved = page_size - usable_size
  if reserved > 0 {
    match bytes.zero(reserved) {
      Ok(data) => { pieces += [data] },
      Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
    }
  }
  Ok(bytes.concat(pieces))
}

proc fast_table_leaf_updated(raw: RawPage, page_number: Int, page_size: Int, usable_size: Int, position: Int, replacing: Bool, rowid: Int, fresh_payload_size: Int, fresh_local: Bytes, fresh_overflow: Int?) -> Result[Bytes?, failure.DbError] {
  let none: Bytes? = null
  let lock = 1073741824 / page_size + 1
  if page_number == lock { return Ok(none) }
  let old_count = raw.ncell
  if replacing and (position < 0 or position >= old_count) { return Ok(none) }
  if !replacing and (position < 0 or position > old_count) { return Ok(none) }
  let fresh_opt = table_leaf_fresh(rowid, fresh_payload_size, fresh_local, fresh_overflow, page_number, lock)?
  if fresh_opt == null { return Ok(none) }
  let fresh_bytes = fresh_opt ?? b""
  let fresh_len = fresh_bytes.len()
  var edits: List[PageEdit] = []
  var first_free = raw.first_free
  if replacing {
    let old_off = cell_offset(raw, position)
    let old_len = table_cell_span(raw, old_off)?
    if old_len < 4 or old_off < 0 or old_off + old_len > usable_size { return Ok(none) }
    if old_len == fresh_len {
      var pieces: List[Bytes] = []
      if old_off > 0 { pieces += [raw.image[..old_off]] }
      pieces += [fresh_bytes]
      if old_off + old_len < usable_size { pieces += [raw.image[old_off + old_len..usable_size]] }
      let reserved = page_size - usable_size
      if reserved > 0 {
        match bytes.zero(reserved) {
          Ok(data) => { pieces += [data] },
          Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
        }
      }
      return Ok(bytes.concat(pieces))
    }
    let added = add_freeblock(raw.image, usable_size, raw.first_free, old_off, old_len)?
    if added == null { return Ok(none) }
    let info = added ?? FreeAdd(first_free: raw.first_free, edits: [])
    first_free = info.first_free
    edits = info.edits
  }
  let old_cs = raw.content_start
  let new_cs = old_cs - fresh_len
  let ncell = if replacing { old_count } else { old_count + 1 }
  let ptr_end = 8 + ncell * 2
  if new_cs < ptr_end or new_cs < 0 { return Ok(none) }
  let header_bytes = leaf_header(13, first_free, ncell, new_cs, raw.fragments)?
  var pieces: List[Bytes] = [header_bytes]
  if position > 0 { pieces += [raw.image[8..8 + position * 2]] }
  pieces += [be_u16(new_cs)]
  if replacing {
    if position + 1 < old_count { pieces += [raw.image[8 + (position + 1) * 2 .. 8 + old_count * 2]] }
  } else if position < old_count {
    pieces += [raw.image[8 + position * 2 .. 8 + old_count * 2]]
  }
  let gap = new_cs - ptr_end
  if gap > 0 {
    match bytes.zero(gap) {
      Ok(data) => { pieces += [data] },
      Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
    }
  }
  pieces += [fresh_bytes]
  if old_cs < usable_size {
    for piece in apply_edits(raw.image, old_cs, usable_size, edits) { pieces += [piece] }
  }
  let reserved = page_size - usable_size
  if reserved > 0 {
    match bytes.zero(reserved) {
      Ok(data) => { pieces += [data] },
      Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
    }
  }
  Ok(bytes.concat(pieces))
}

proc fast_leaf_removed(raw: RawPage, page_number: Int, page_size: Int, usable_size: Int, position: Int, kind_byte: Int) -> Result[Bytes?, failure.DbError] {
  let none: Bytes? = null
  let lock = 1073741824 / page_size + 1
  if page_number == lock { return Ok(none) }
  let old_count = raw.ncell
  if position < 0 or position >= old_count { return Ok(none) }
  let old_off = cell_offset(raw, position)
  let old_len = if kind_byte == 10 { index_cell_span(raw, old_off)? } else { table_cell_span(raw, old_off)? }
  if old_len < 4 or old_off < raw.content_start or old_off + old_len > usable_size { return Ok(none) }
  let added = add_freeblock(raw.image, usable_size, raw.first_free, old_off, old_len)?
  if added == null { return Ok(none) }
  let info = added ?? FreeAdd(first_free: raw.first_free, edits: [])
  let ncell = old_count - 1
  let ptr_end = 8 + ncell * 2
  let cs = raw.content_start
  if cs < ptr_end { return Ok(none) }
  let header_bytes = leaf_header(kind_byte, info.first_free, ncell, cs, raw.fragments)?
  var pieces: List[Bytes] = [header_bytes]
  if position > 0 { pieces += [raw.image[8..8 + position * 2]] }
  if position + 1 < old_count { pieces += [raw.image[8 + (position + 1) * 2 .. 8 + old_count * 2]] }
  let gap = cs - ptr_end
  if gap > 0 {
    match bytes.zero(gap) {
      Ok(data) => { pieces += [data] },
      Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
    }
  }
  if cs < usable_size {
    for piece in apply_edits(raw.image, cs, usable_size, info.edits) { pieces += [piece] }
  }
  let reserved = page_size - usable_size
  if reserved > 0 {
    match bytes.zero(reserved) {
      Ok(data) => { pieces += [data] },
      Err(_) => { return Err(failure.DbError.Misuse(message: "zero fill failed")) },
    }
  }
  Ok(bytes.concat(pieces))
}

## Encodes an index leaf page with fresh inserted at position, replacing the cell at position when replacing is true. Internal pages outside page 1 append the fresh cell below the content area and record a replaced cell as a freeblock; page 1 and pages without room fall back to the canonical rebuild. Returns null when the pointer array or cells do not fit.
export proc encode_index_leaf_updated(raw: RawPage, page_number: Int, page_size: Int, usable_size: Int, header_prefix: Bytes?, position: Int, replacing: Bool, fresh_payload_size: Int, fresh_local: Bytes, fresh_overflow: Int?) -> Result[Bytes?, failure.DbError] {
  if page_number == 1 or header_prefix != null {
    return rebuild_index_leaf_updated(raw, page_number, page_size, usable_size, header_prefix, position, replacing, fresh_payload_size, fresh_local, fresh_overflow)
  }
  let fast = fast_index_leaf_updated(raw, page_number, page_size, usable_size, position, replacing, fresh_payload_size, fresh_local, fresh_overflow)?
  if fast != null { return Ok(fast) }
  rebuild_index_leaf_updated(raw, page_number, page_size, usable_size, header_prefix, position, replacing, fresh_payload_size, fresh_local, fresh_overflow)
}

## Encodes a table leaf page with fresh inserted at position, replacing the cell at position when replacing is true. Internal pages outside page 1 append the fresh cell below the content area and record a replaced cell as a freeblock; page 1 and pages without room fall back to the canonical rebuild. Returns null when the pointer array or cells do not fit.
export proc encode_table_leaf_updated(raw: RawPage, page_number: Int, page_size: Int, usable_size: Int, header_prefix: Bytes?, position: Int, replacing: Bool, fresh_rowid: Int, fresh_payload_size: Int, fresh_local: Bytes, fresh_overflow: Int?) -> Result[Bytes?, failure.DbError] {
  if page_number == 1 or header_prefix != null {
    return rebuild_table_leaf_updated(raw, page_number, page_size, usable_size, header_prefix, position, replacing, fresh_rowid, fresh_payload_size, fresh_local, fresh_overflow)
  }
  let fast = fast_table_leaf_updated(raw, page_number, page_size, usable_size, position, replacing, fresh_rowid, fresh_payload_size, fresh_local, fresh_overflow)?
  if fast != null { return Ok(fast) }
  rebuild_table_leaf_updated(raw, page_number, page_size, usable_size, header_prefix, position, replacing, fresh_rowid, fresh_payload_size, fresh_local, fresh_overflow)
}

## Encodes an index leaf page with the cell at position removed, recording the freed bytes as a freeblock; page 1 and irregular pages fall back to the canonical rebuild. Returns null when the page cannot be encoded.
export proc encode_index_leaf_removed(raw: RawPage, page_number: Int, page_size: Int, usable_size: Int, header_prefix: Bytes?, position: Int) -> Result[Bytes?, failure.DbError] {
  if page_number == 1 or header_prefix != null { return Ok(null) }
  fast_leaf_removed(raw, page_number, page_size, usable_size, position, 10)
}

## Encodes a table leaf page with the cell at position removed, recording the freed bytes as a freeblock; page 1 and irregular pages fall back to the canonical rebuild. Returns null when the page cannot be encoded.
export proc encode_table_leaf_removed(raw: RawPage, page_number: Int, page_size: Int, usable_size: Int, header_prefix: Bytes?, position: Int) -> Result[Bytes?, failure.DbError] {
  if page_number == 1 or header_prefix != null { return Ok(null) }
  fast_leaf_removed(raw, page_number, page_size, usable_size, position, 13)
}
