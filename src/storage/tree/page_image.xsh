##! Compact b-tree page image assembly for the tree writers, byte-compatible with
##! storage.codec.page.encode. Each cell payload is copied once into byte chunks
##! instead of a page-wide byte list, keeping page rewrites proportional to the
##! page size rather than the cell count times the page size.

use src.contracts.failure
use src.storage.codec.page as pagecodec
use src.storage.codec.varint

const MIN_CELL_SIZE = 4

pure empty_bytes() -> Bytes {
  bytes.from_text("")
}

pure zero_bytes(count: Int) -> Bytes {
  if count <= 0 { return empty_bytes() }
  match bytes.zero(count) {
    Ok(data) => data,
    Err(_) => empty_bytes(),
  }
}

pure be_u32(value: Int) -> Bytes {
  let bytes_list: List[Int] = [
    value.word_shr(24).word_and(255),
    value.word_shr(16).word_and(255),
    value.word_shr(8).word_and(255),
    value.word_and(255)
  ]
  match bytes.from_ints(bytes_list) {
    Ok(buffer) => buffer,
    Err(_) => empty_bytes(),
  }
}

pure varint_bytes(value: Int) -> Bytes {
  if value >= 0 and value < 128 {
    match bytes.from_ints([value]) {
      Ok(buffer) => return buffer,
      Err(_) => return empty_bytes(),
    }
  }
  if value >= 0 and value < 16384 {
    match bytes.from_ints([128 + (value.word_shr(7)), value.word_and(127)]) {
      Ok(buffer) => return buffer,
      Err(_) => return empty_bytes(),
    }
  }
  varint.encode(value)
}

pure check_reference(reference: Int, page_number: Int, lock: Int, what: Str) -> Result[Unit, failure.DbError] {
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

pure overflow_suffix(overflow: Int?, needs_overflow: Bool, page_number: Int, lock: Int, what: Str) -> Result[Bytes, failure.DbError] {
  if needs_overflow {
    if overflow == null {
      return Err(failure.DbError.Misuse(message: what + " cell needs an overflow page number"))
    }
    let value = overflow ?? 0
    check_reference(value, page_number, lock, what + " overflow")?
    return Ok(be_u32(value))
  }
  if overflow != null {
    return Err(failure.DbError.Misuse(message: what + " cell has an overflow page number for a local payload"))
  }
  Ok(empty_bytes())
}

pure page_size_is_valid(size: Int) -> Bool {
  size == 512 or size == 1024 or size == 2048 or size == 4096 or size == 8192 or size == 16384 or size == 32768 or size == 65536
}

pure page_type_byte(kind: pagecodec.PageKind) -> Int {
  match kind {
    pagecodec.InteriorIndex => 2,
    pagecodec.InteriorTable => 5,
    pagecodec.LeafIndex => 10,
    pagecodec.LeafTable => 13,
  }
}

## Encodes a compact b-tree page image from typed cells, dropping freeblocks and fragments.
export proc encode(content: pagecodec.PageContent, page_number: Int, page_size: Int, usable_size: Int, header_prefix: Bytes?) -> Result[Bytes, failure.DbError] {
  if page_number < 1 {
    return Err(failure.DbError.Range(message: "page number must be positive"))
  }
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"invalid page size {page_size}"))
  }
  if usable_size < 480 or usable_size > page_size or page_size - usable_size > 255 {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"invalid usable size {usable_size} for page size {page_size}"))
  }
  let lock = 1073741824 / page_size + 1
  if page_number == lock {
    return Err(failure.DbError.Unsupported(feature: "lock-byte page", message: f"page {page_number} is the lock-byte page"))
  }
  if page_number == 1 {
    if header_prefix == null {
      return Err(failure.DbError.Corrupt(page: 1, message: "page 1 encoding requires a 100-byte database header prefix"))
    }
    let prefix_len = (header_prefix ?? empty_bytes()).len()
    if prefix_len != 100 {
      return Err(failure.DbError.Corrupt(page: 1, message: f"database header prefix has length {prefix_len}, expected 100"))
    }
  } else if header_prefix != null {
    return Err(failure.DbError.Misuse(message: "database header prefix applies only to page 1"))
  }
  let kind = content.kind
  let interior = match kind {
    pagecodec.InteriorIndex => true,
    pagecodec.InteriorTable => true,
    pagecodec.LeafIndex => false,
    pagecodec.LeafTable => false,
  }
  let header_size = if interior { 12 } else { 8 }
  var right_value = 0
  if interior {
    if content.right_child == null {
      return Err(failure.DbError.Misuse(message: "interior page requires a right child"))
    }
    let rc = content.right_child ?? 0
    if rc <= 0 or rc > 4294967295 {
      return Err(failure.DbError.Misuse(message: "right child page number is outside the unsigned 32-bit range"))
    }
    if rc == page_number {
      return Err(failure.DbError.Misuse(message: "right child points to the page being encoded"))
    }
    if rc == lock {
      return Err(failure.DbError.Misuse(message: "right child is the lock-byte page"))
    }
    right_value = rc
  } else if content.right_child != null {
    return Err(failure.DbError.Misuse(message: "leaf page must not have a right child"))
  }
  let pad_zero = zero_bytes(MIN_CELL_SIZE)
  var cell_chunks: List[Bytes] = []
  match kind {
    pagecodec.LeafIndex => {
      for item in content.cells {
        match item {
          pagecodec.IndexLeaf(cell) => {
            if cell.payload_size < 0 {
              return Err(failure.DbError.Misuse(message: "negative payload size"))
            }
            var chunk = bytes.concat([varint_bytes(cell.payload_size), cell.local_payload])
            if cell.local_payload.len() < cell.payload_size or cell.overflow_page != null {
              let suffix = overflow_suffix(cell.overflow_page, cell.local_payload.len() < cell.payload_size, page_number, lock, "index leaf")?
              if suffix.len() > 0 { chunk = bytes.concat([chunk, suffix]) }
            }
            if chunk.len() < MIN_CELL_SIZE { chunk = bytes.concat([chunk, pad_zero[..MIN_CELL_SIZE - chunk.len()]]) }
            cell_chunks += [chunk]
          },
          else => return Err(failure.DbError.Misuse(message: "cell kind does not match a leaf index page")),
        }
      }
    },
    pagecodec.LeafTable => {
      for item in content.cells {
        match item {
          pagecodec.TableLeaf(cell) => {
            if cell.payload_size < 0 {
              return Err(failure.DbError.Misuse(message: "negative payload size"))
            }
            var chunk = bytes.concat([varint_bytes(cell.payload_size), varint_bytes(cell.rowid), cell.local_payload])
            if cell.local_payload.len() < cell.payload_size or cell.overflow_page != null {
              let suffix = overflow_suffix(cell.overflow_page, cell.local_payload.len() < cell.payload_size, page_number, lock, "table leaf")?
              if suffix.len() > 0 { chunk = bytes.concat([chunk, suffix]) }
            }
            if chunk.len() < MIN_CELL_SIZE { chunk = bytes.concat([chunk, pad_zero[..MIN_CELL_SIZE - chunk.len()]]) }
            cell_chunks += [chunk]
          },
          else => return Err(failure.DbError.Misuse(message: "cell kind does not match a table leaf page")),
        }
      }
    },
    pagecodec.InteriorIndex => {
      for item in content.cells {
        match item {
          pagecodec.IndexInterior(cell) => {
            check_reference(cell.left_child, page_number, lock, "index interior left child")?
            if cell.payload_size < 0 {
              return Err(failure.DbError.Misuse(message: "negative payload size"))
            }
            var chunk = bytes.concat([be_u32(cell.left_child), varint_bytes(cell.payload_size), cell.local_payload])
            if cell.local_payload.len() < cell.payload_size or cell.overflow_page != null {
              let suffix = overflow_suffix(cell.overflow_page, cell.local_payload.len() < cell.payload_size, page_number, lock, "index interior")?
              if suffix.len() > 0 { chunk = bytes.concat([chunk, suffix]) }
            }
            if chunk.len() < MIN_CELL_SIZE { chunk = bytes.concat([chunk, pad_zero[..MIN_CELL_SIZE - chunk.len()]]) }
            cell_chunks += [chunk]
          },
          else => return Err(failure.DbError.Misuse(message: "cell kind does not match an interior index page")),
        }
      }
    },
    pagecodec.InteriorTable => {
      for item in content.cells {
        match item {
          pagecodec.TableInterior(cell) => {
            check_reference(cell.left_child, page_number, lock, "table interior left child")?
            var chunk = bytes.concat([be_u32(cell.left_child), varint_bytes(cell.key)])
            if chunk.len() < MIN_CELL_SIZE { chunk = bytes.concat([chunk, pad_zero[..MIN_CELL_SIZE - chunk.len()]]) }
            cell_chunks += [chunk]
          },
          else => return Err(failure.DbError.Misuse(message: "cell kind does not match an interior table page")),
        }
      }
    },
  }
  let ncell = cell_chunks.len()
  if ncell > 65535 {
    return Err(failure.DbError.TooBig(message: "cell count exceeds 65535"))
  }
  let hdr = if page_number == 1 { 100 } else { 0 }
  let ptr_start = hdr + header_size
  if ptr_start > usable_size {
    return Err(failure.DbError.TooBig(message: "b-tree header and pointer array do not fit on the page"))
  }
  if ncell > (usable_size - ptr_start) / 2 {
    return Err(failure.DbError.TooBig(message: "cell pointer array does not fit on the page"))
  }
  let ptr_end = ptr_start + ncell * 2
  var remaining = usable_size - ptr_end
  var total_cells = 0
  for chunk in cell_chunks {
    if chunk.len() > remaining {
      return Err(failure.DbError.TooBig(message: "cells do not fit on the page"))
    }
    remaining -= chunk.len()
    total_cells += chunk.len()
  }
  let content_start = usable_size - total_cells
  if content_start < ptr_end {
    return Err(failure.DbError.TooBig(message: "cells overlap the cell pointer array"))
  }
  let content_raw = if content_start == 65536 { 0 } else { content_start }
  var head: List[Int] = []
  var fill = 0
  while fill < ptr_end {
    head += [0]
    fill += 1
  }
  if page_number == 1 {
    let prefix = header_prefix ?? empty_bytes()
    var i = 0
    while i < 100 {
      head[i] = prefix.byte_at(i) ?? 0
      i += 1
    }
  }
  head[hdr] = page_type_byte(kind)
  head[hdr + 3] = ncell.word_shr(8).word_and(255)
  head[hdr + 4] = ncell.word_and(255)
  head[hdr + 5] = content_raw.word_shr(8).word_and(255)
  head[hdr + 6] = content_raw.word_and(255)
  if interior {
    var j = 0
    while j < 4 {
      head[hdr + 8 + j] = right_value.word_shr((3 - j) * 8).word_and(255)
      j += 1
    }
  }
  var position = content_start
  var cell_index = 0
  while cell_index < ncell {
    if position > 65535 {
      return Err(failure.DbError.TooBig(message: "cell offset exceeds the two-byte pointer range"))
    }
    head[ptr_start + cell_index * 2] = position.word_shr(8).word_and(255)
    head[ptr_start + cell_index * 2 + 1] = position.word_and(255)
    position += cell_chunks[cell_index].len()
    cell_index += 1
  }
  let head_bytes = match bytes.from_ints(head) {
    Ok(buffer) => buffer,
    Err(error) => { return Err(failure.DbError.Misuse(message: error.message)) },
  }
  var pieces: List[Bytes] = [head_bytes]
  let gap = content_start - ptr_end
  if gap > 0 { pieces += [zero_bytes(gap)] }
  if cell_chunks.len() > 0 { pieces += [bytes.concat(cell_chunks)] }
  let reserved = page_size - usable_size
  if reserved > 0 { pieces += [zero_bytes(reserved)] }
  Ok(bytes.concat(pieces))
}
