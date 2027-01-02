##! SQLite b-tree page, overflow page and freelist page codec.

use src.contracts.failure
use src.storage.codec.varint

## The four SQLite b-tree page kinds.
export enum PageKind { InteriorIndex, InteriorTable, LeafIndex, LeafTable }

## A freeblock: its page offset and total size including the four-byte freeblock header.
export type Freeblock = {offset: Int, size: Int}

## A table leaf cell with its local payload slice and optional overflow link.
export type TableLeafCell = {rowid: Int, payload_size: Int, local_payload: Bytes, overflow_page: Int?}

## A table interior cell pointing at a left child and carrying a rowid key.
export type TableInteriorCell = {left_child: Int, key: Int}

## An index leaf cell with its local payload slice and optional overflow link.
export type IndexLeafCell = {payload_size: Int, local_payload: Bytes, overflow_page: Int?}

## An index interior cell pointing at a left child and carrying a local payload slice.
export type IndexInteriorCell = {left_child: Int, payload_size: Int, local_payload: Bytes, overflow_page: Int?}

## A decoded b-tree cell.
export enum Cell {
  TableLeaf(TableLeafCell),
  TableInterior(TableInteriorCell),
  IndexLeaf(IndexLeafCell),
  IndexInterior(IndexInteriorCell),
}

## A decoded b-tree page with its cells, freeblocks, fragments and content offset.
export type BTreePage = {kind: PageKind, cells: List[Cell], right_child: Int?, freeblocks: List[Freeblock], fragments: Int, content_offset: Int}

## The kind, cells and right child needed to encode a b-tree page.
export type PageContent = {kind: PageKind, cells: List[Cell], right_child: Int?}

## One overflow page link and its data bytes.
export type OverflowPage = {next_page: Int, data: Bytes}

## One freelist trunk page: the next trunk link and the leaf page numbers it carries.
export type FreelistTrunk = {next_trunk: Int, leaves: List[Int]}

## Pointer-map entry kind for the root page of a table or index.
export const PTRMAP_ROOTPAGE = 1
## Pointer-map entry kind for a page on the freelist.
export const PTRMAP_FREEPAGE = 2
## Pointer-map entry kind for the first overflow page of a cell.
export const PTRMAP_OVERFLOW1 = 3
## Pointer-map entry kind for any later overflow page of a cell.
export const PTRMAP_OVERFLOW2 = 4
## Pointer-map entry kind for a b-tree child page.
export const PTRMAP_BTREE = 5

# SQLite allocates at least this many bytes for every cell, so shorter cells are padded.
const MIN_CELL_SIZE = 4

type Span = {start: Int, end: Int}
type ParsedCell = {cell: Cell, length: Int}

## Returns the offset of the b-tree header inside a page image: 100 on page 1, 0 elsewhere.
export pure header_offset(page_number: Int) -> Int {
  if page_number == 1 { 100 } else { 0 }
}

## Returns the page number containing SQLite's 1 GiB lock byte for page_size.
export pure lock_byte_page(page_size: Int) -> Result[Int, failure.DbError] {
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Range(message: f"invalid page size {page_size}"))
  }
  Ok(1073741824 / page_size + 1)
}

## Reports whether page_number is the lock-byte page for page_size.
export pure is_lock_byte_page(page_number: Int, page_size: Int) -> Bool {
  if page_size != 512 and page_size != 1024 and page_size != 2048 and page_size != 4096 and page_size != 8192 and page_size != 16384 and page_size != 32768 and page_size != 65536 {
    return false
  }
  page_number == 1073741824 / page_size + 1
}

## Returns the pointer-map page number holding the entry for page_number in an auto-vacuum database: 0 for page 1, and the page after the lock-byte page when the pointer map would land on it.
export pure pointer_map_page(usable_size: Int, page_size: Int, page_number: Int) -> Int {
  if page_number < 2 { return 0 }
  let per_map = usable_size / 5 + 1
  let index = (page_number - 2) / per_map
  var candidate = index * per_map + 2
  let lock = 1073741824 / page_size + 1
  if candidate == lock { candidate += 1 }
  candidate
}

## Reports whether page_number is a pointer-map page of an auto-vacuum database with this usable and page size.
export pure is_pointer_map_page(usable_size: Int, page_size: Int, page_number: Int) -> Bool {
  page_number >= 2 and pointer_map_page(usable_size, page_size, page_number) == page_number
}

## Returns the local table-leaf payload length for an untrusted payload size.
export pure table_leaf_local_length(usable_size: Int, payload_size: Int) -> Result[Int, failure.DbError] {
  if usable_size < 480 or usable_size > 65536 {
    return Err(failure.DbError.Range(message: f"usable size {usable_size} is outside 480 to 65536"))
  }
  if payload_size < 0 {
    return Err(failure.DbError.Range(message: "payload size must not be negative"))
  }
  Ok(table_local(usable_size, payload_size))
}

## Returns the local index-page payload length for an untrusted payload size.
export pure index_local_length(usable_size: Int, payload_size: Int) -> Result[Int, failure.DbError] {
  if usable_size < 480 or usable_size > 65536 {
    return Err(failure.DbError.Range(message: f"usable size {usable_size} is outside 480 to 65536"))
  }
  if payload_size < 0 {
    return Err(failure.DbError.Range(message: "payload size must not be negative"))
  }
  Ok(index_local(usable_size, payload_size))
}

## Decodes and validates a complete b-tree page image.
export pure decode(data: Bytes, page_number: Int, usable_size: Int) -> Result[BTreePage, failure.DbError] {
  let page_size = data.len()
  validate_page_geometry(page_size, usable_size, page_number)?
  let lock = 1073741824 / page_size + 1
  if page_number == lock {
    return Err(failure.DbError.Unsupported(feature: "lock-byte page", message: f"page {page_number} is the lock-byte page"))
  }
  let usable = data[..usable_size]
  let hdr = header_offset(page_number)
  if hdr + 8 > usable_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: "b-tree header exceeds usable size"))
  }
  let raw_type = usable.byte_at(hdr) ?? 0
  let kind: PageKind = if raw_type == 2 {
    InteriorIndex
  } else if raw_type == 5 {
    InteriorTable
  } else if raw_type == 10 {
    LeafIndex
  } else if raw_type == 13 {
    LeafTable
  } else {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"unknown b-tree page type {raw_type}"))
  }
  let interior = is_interior(kind)
  let header_size = if interior { 12 } else { 8 }
  if hdr + header_size > usable_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: "b-tree header exceeds usable size"))
  }
  let first_free = read_u16(usable, hdr + 1) ?? 0
  let ncell = read_u16(usable, hdr + 3) ?? 0
  let content_raw = read_u16(usable, hdr + 5) ?? 0
  let content_start = if content_raw == 0 { 65536 } else { content_raw }
  let fragments = usable.byte_at(hdr + 7) ?? 0
  let ptr_start = hdr + header_size
  if ncell > (usable_size - ptr_start) / 2 {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"cell pointer array count {ncell} exceeds usable page"))
  }
  let ptr_end = ptr_start + ncell * 2
  if content_start < ptr_end or content_start > usable_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"cell content offset {content_start} is outside the b-tree area"))
  }
  if fragments > 60 {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"fragmented byte count {fragments} exceeds 60"))
  }
  var right_child: Int? = null
  if interior {
    let raw_right = read_u32(usable, hdr + 8) ?? 0
    validate_page_reference(raw_right, page_number, lock, "interior right child")?
    right_child = raw_right
  }
  var freeblocks: List[Freeblock] = []
  var free_cur = first_free
  var free_prev = 0
  var free_steps = 0
  while free_cur != 0 {
    free_steps += 1
    if free_steps > 16384 {
      return Err(failure.DbError.Corrupt(page: page_number, message: "freeblock chain exceeds page capacity"))
    }
    if free_cur < content_start or free_cur > usable_size - 4 {
      return Err(failure.DbError.Corrupt(page: page_number, message: f"freeblock offset {free_cur} is outside the cell content area"))
    }
    if free_cur <= free_prev {
      return Err(failure.DbError.Corrupt(page: page_number, message: "freeblock chain is not strictly increasing"))
    }
    let next_free = read_u16(usable, free_cur) ?? 0
    let size = read_u16(usable, free_cur + 2) ?? 0
    if size < 4 {
      return Err(failure.DbError.Corrupt(page: page_number, message: f"freeblock size {size} is smaller than four bytes"))
    }
    if size > usable_size - free_cur {
      return Err(failure.DbError.Corrupt(page: page_number, message: f"freeblock at {free_cur} exceeds usable page"))
    }
    if next_free != 0 {
      if next_free <= free_cur {
        return Err(failure.DbError.Corrupt(page: page_number, message: "freeblock chain is not strictly increasing"))
      }
      if next_free < content_start or next_free > usable_size - 4 {
        return Err(failure.DbError.Corrupt(page: page_number, message: f"freeblock offset {next_free} is outside the cell content area"))
      }
    }
    freeblocks += [Freeblock(offset: free_cur, size: size)]
    free_prev = free_cur
    free_cur = next_free
  }
  var cells: List[Cell] = []
  var spans: List[Span] = []
  for i in range(ncell) {
    let pointer_offset = ptr_start + i * 2
    let cell_offset = read_u16(usable, pointer_offset) ?? 0
    if cell_offset < content_start or cell_offset >= usable_size {
      return Err(failure.DbError.Corrupt(page: page_number, message: f"cell {i} offset {cell_offset} is outside the cell content area"))
    }
    let parsed_result = match kind {
      InteriorIndex => parse_index_interior(usable, cell_offset, page_number, usable_size, lock)
      InteriorTable => parse_table_interior(usable, cell_offset, page_number, usable_size, lock)
      LeafIndex => parse_index_leaf(usable, cell_offset, page_number, usable_size, lock)
      LeafTable => parse_table_leaf(usable, cell_offset, page_number, usable_size, lock)
    }
    let parsed = parsed_result?
    let allocated = if parsed.length < MIN_CELL_SIZE { MIN_CELL_SIZE } else { parsed.length }
    if parsed.length <= 0 or allocated > usable_size - cell_offset {
      return Err(failure.DbError.Corrupt(page: page_number, message: f"cell {i} length is outside the page"))
    }
    cells += [parsed.cell]
    spans += [Span(start: cell_offset, end: cell_offset + allocated)]
  }
  for block in freeblocks {
    spans += [Span(start: block.offset, end: block.offset + block.size)]
  }
  let ordered = spans |> sort-by .start
  var occupied = 0
  for i in range(ordered.len()) {
    let span = ordered[i]
    if span.start < content_start or span.end > usable_size {
      return Err(failure.DbError.Corrupt(page: page_number, message: "cell or freeblock lies outside the cell content area"))
    }
    if i > 0 {
      let previous = ordered[i - 1]
      if span.start < previous.end {
        return Err(failure.DbError.Corrupt(page: page_number, message: "cells or freeblocks overlap"))
      }
    }
    occupied += span.end - span.start
  }
  let available = usable_size - content_start
  if occupied > available {
    return Err(failure.DbError.Corrupt(page: page_number, message: "page regions exceed the cell content area"))
  }
  if fragments > available - occupied {
    return Err(failure.DbError.Corrupt(page: page_number, message: "fragments exceed unallocated cell content bytes"))
  }
  Ok(BTreePage(
    kind: kind,
    cells: cells,
    right_child: right_child,
    freeblocks: freeblocks,
    fragments: fragments,
    content_offset: content_start,
  ))
}

## Encodes a compact b-tree page image from typed cells, dropping freeblocks and fragments.
export pure encode(content: PageContent, page_number: Int, page_size: Int, usable_size: Int, header_prefix: Bytes?) -> Result[Bytes, failure.DbError] {
  validate_page_geometry(page_size, usable_size, page_number)?
  let lock = 1073741824 / page_size + 1
  if page_number == lock {
    return Err(failure.DbError.Unsupported(feature: "lock-byte page", message: f"page {page_number} is the lock-byte page"))
  }
  if page_number == 1 {
    if header_prefix == null {
      return Err(failure.DbError.Corrupt(page: 1, message: "page 1 encoding requires a 100-byte database header prefix"))
    }
    let prefix_len = (header_prefix ?? bytes.from_text("")).len()
    if prefix_len != 100 {
      return Err(failure.DbError.Corrupt(page: 1, message: f"database header prefix has length {prefix_len}, expected 100"))
    }
  } else if header_prefix != null {
    return Err(failure.DbError.Misuse(message: "database header prefix applies only to page 1"))
  }
  let kind = content.kind
  let interior = is_interior(kind)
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
  var cell_chunks: List[Bytes] = []
  for item in content.cells {
    let encoded_result = match kind {
      InteriorIndex => match item {
        IndexInterior(cell) => encode_index_interior_cell(cell, page_number, usable_size, lock)
        else => Err(failure.DbError.Misuse(message: "cell kind does not match an interior index page"))
      }
      InteriorTable => match item {
        TableInterior(cell) => encode_table_interior_cell(cell, page_number, lock)
        else => Err(failure.DbError.Misuse(message: "cell kind does not match an interior table page"))
      }
      LeafIndex => match item {
        IndexLeaf(cell) => encode_index_leaf_cell(cell, page_number, usable_size, lock)
        else => Err(failure.DbError.Misuse(message: "cell kind does not match a leaf index page"))
      }
      LeafTable => match item {
        TableLeaf(cell) => encode_table_leaf_cell(cell, page_number, usable_size, lock)
        else => Err(failure.DbError.Misuse(message: "cell kind does not match a leaf table page"))
      }
    }
    var chunk = encoded_result?
    while chunk.len() < MIN_CELL_SIZE {
      chunk = bytes.concat([chunk, bytes_of([0])])
    }
    cell_chunks += [chunk]
  }
  let ncell = cell_chunks.len()
  if ncell > 65535 {
    return Err(failure.DbError.TooBig(message: "cell count exceeds 65535"))
  }
  let hdr = header_offset(page_number)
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
  var out: List[Int] = []
  for i in range(page_size) {
    out += [0]
  }
  if page_number == 1 {
    let prefix = header_prefix ?? bytes.from_text("")
    for i in range(100) {
      out[i] = prefix.byte_at(i) ?? 0
    }
  }
  out[hdr] = page_type_byte(kind)
  out[hdr + 3] = ncell.word_shr(8).word_and(255)
  out[hdr + 4] = ncell.word_and(255)
  out[hdr + 5] = content_raw.word_shr(8).word_and(255)
  out[hdr + 6] = content_raw.word_and(255)
  if interior {
    for j in range(4) {
      out[hdr + 8 + j] = right_value.word_shr((3 - j) * 8).word_and(255)
    }
  }
  var position = content_start
  for i in range(ncell) {
    if position > 65535 {
      return Err(failure.DbError.TooBig(message: "cell offset exceeds the two-byte pointer range"))
    }
    out[ptr_start + i * 2] = position.word_shr(8).word_and(255)
    out[ptr_start + i * 2 + 1] = position.word_and(255)
    let chunk = cell_chunks[i]
    for j in range(chunk.len()) {
      out[position + j] = chunk.byte_at(j) ?? 0
    }
    position += chunk.len()
  }
  bytes_result(out)
}

## Decodes an overflow page link and its available data bytes.
export pure decode_overflow_page(data: Bytes, page_number: Int, usable_size: Int) -> Result[OverflowPage, failure.DbError] {
  let page_size = data.len()
  validate_page_geometry(page_size, usable_size, page_number)?
  let lock = 1073741824 / page_size + 1
  if page_number == lock {
    return Err(failure.DbError.Corrupt(page: page_number, message: "overflow page is the lock-byte page"))
  }
  let usable = data[..usable_size]
  let next_page = read_u32(usable, 0) ?? 0
  if next_page == page_number {
    return Err(failure.DbError.Corrupt(page: page_number, message: "overflow page points to itself"))
  }
  if next_page == lock {
    return Err(failure.DbError.Corrupt(page: page_number, message: "overflow chain enters the lock-byte page"))
  }
  Ok(OverflowPage(next_page: next_page, data: usable[4..usable_size]))
}

## Encodes an overflow page image from its next link and data bytes.
export pure encode_overflow_page(overflow: OverflowPage, page_number: Int, page_size: Int, usable_size: Int) -> Result[Bytes, failure.DbError] {
  validate_page_geometry(page_size, usable_size, page_number)?
  let lock = 1073741824 / page_size + 1
  if page_number == lock {
    return Err(failure.DbError.Misuse(message: "cannot encode an overflow page at the lock-byte page"))
  }
  if overflow.next_page < 0 or overflow.next_page > 4294967295 {
    return Err(failure.DbError.Misuse(message: "overflow next page number is outside the unsigned 32-bit range"))
  }
  if overflow.next_page != 0 {
    if overflow.next_page == page_number {
      return Err(failure.DbError.Misuse(message: "overflow page points to itself"))
    }
    if overflow.next_page == lock {
      return Err(failure.DbError.Misuse(message: "overflow chain enters the lock-byte page"))
    }
  }
  if overflow.data.len() > usable_size - 4 {
    return Err(failure.DbError.TooBig(message: "overflow payload exceeds page capacity"))
  }
  var out: List[Int] = []
  for i in range(page_size) {
    out += [0]
  }
  for j in range(4) {
    out[j] = overflow.next_page.word_shr((3 - j) * 8).word_and(255)
  }
  for j in range(overflow.data.len()) {
    out[4 + j] = overflow.data.byte_at(j) ?? 0
  }
  bytes_result(out)
}

## Decodes and validates a freelist trunk page.
export pure decode_freelist_trunk(data: Bytes, page_number: Int, usable_size: Int) -> Result[FreelistTrunk, failure.DbError] {
  let page_size = data.len()
  validate_page_geometry(page_size, usable_size, page_number)?
  let lock = 1073741824 / page_size + 1
  if page_number == lock {
    return Err(failure.DbError.Corrupt(page: page_number, message: "freelist trunk is the lock-byte page"))
  }
  let usable = data[..usable_size]
  let next_trunk = read_u32(usable, 0) ?? 0
  if next_trunk != 0 {
    if next_trunk == page_number {
      return Err(failure.DbError.Corrupt(page: page_number, message: "freelist trunk points to itself"))
    }
    if next_trunk == lock {
      return Err(failure.DbError.Corrupt(page: page_number, message: "freelist trunk chain enters the lock-byte page"))
    }
  }
  let count = read_u32(usable, 4) ?? 0
  let capacity = (usable_size - 8) / 4
  if count > capacity {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"freelist trunk leaf count {count} exceeds capacity {capacity}"))
  }
  var leaves: List[Int] = []
  for i in range(count) {
    let leaf = read_u32(usable, 8 + i * 4) ?? 0
    if leaf == 0 {
      return Err(failure.DbError.Corrupt(page: page_number, message: "freelist leaf page number is zero"))
    }
    if leaf == page_number {
      return Err(failure.DbError.Corrupt(page: page_number, message: "freelist leaf lists its own trunk page"))
    }
    if leaf == lock {
      return Err(failure.DbError.Corrupt(page: page_number, message: "freelist leaf is the lock-byte page"))
    }
    leaves += [leaf]
  }
  Ok(FreelistTrunk(next_trunk: next_trunk, leaves: leaves))
}

## Encodes a freelist trunk page image.
export pure encode_freelist_trunk(trunk: FreelistTrunk, page_number: Int, page_size: Int, usable_size: Int) -> Result[Bytes, failure.DbError] {
  validate_page_geometry(page_size, usable_size, page_number)?
  let lock = 1073741824 / page_size + 1
  if page_number == lock {
    return Err(failure.DbError.Misuse(message: "cannot encode a freelist trunk at the lock-byte page"))
  }
  if trunk.next_trunk < 0 or trunk.next_trunk > 4294967295 {
    return Err(failure.DbError.Misuse(message: "freelist next trunk is outside the unsigned 32-bit range"))
  }
  if trunk.next_trunk != 0 {
    if trunk.next_trunk == page_number {
      return Err(failure.DbError.Misuse(message: "freelist trunk points to itself"))
    }
    if trunk.next_trunk == lock {
      return Err(failure.DbError.Misuse(message: "freelist trunk chain enters the lock-byte page"))
    }
  }
  let capacity = (usable_size - 8) / 4
  if trunk.leaves.len() > capacity {
    return Err(failure.DbError.TooBig(message: "freelist leaf list exceeds page capacity"))
  }
  for leaf in trunk.leaves {
    if leaf <= 0 or leaf > 4294967295 {
      return Err(failure.DbError.Misuse(message: "freelist leaf page number is outside the unsigned 32-bit range"))
    }
    if leaf == page_number {
      return Err(failure.DbError.Misuse(message: "freelist leaf lists its own trunk page"))
    }
    if leaf == lock {
      return Err(failure.DbError.Misuse(message: "freelist leaf is the lock-byte page"))
    }
  }
  var out: List[Int] = []
  for i in range(page_size) {
    out += [0]
  }
  for j in range(4) {
    out[j] = trunk.next_trunk.word_shr((3 - j) * 8).word_and(255)
  }
  let count = trunk.leaves.len()
  for j in range(4) {
    out[4 + j] = count.word_shr((3 - j) * 8).word_and(255)
  }
  for i in range(count) {
    let leaf = trunk.leaves[i]
    for j in range(4) {
      out[8 + i * 4 + j] = leaf.word_shr((3 - j) * 8).word_and(255)
    }
  }
  bytes_result(out)
}

pure page_size_is_valid(size: Int) -> Bool {
  size == 512 or size == 1024 or size == 2048 or size == 4096 or size == 8192 or size == 16384 or size == 32768 or size == 65536
}

pure validate_page_geometry(page_size: Int, usable_size: Int, page_number: Int) -> Result[Unit, failure.DbError] {
  if page_number < 1 {
    return Err(failure.DbError.Range(message: "page number must be positive"))
  }
  if !page_size_is_valid(page_size) {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"invalid page size {page_size}"))
  }
  if usable_size < 480 or usable_size > page_size or page_size - usable_size > 255 {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"invalid usable size {usable_size} for page size {page_size}"))
  }
  Ok(())
}

pure is_interior(kind: PageKind) -> Bool {
  match kind {
    InteriorIndex => true
    InteriorTable => true
    LeafIndex => false
    LeafTable => false
  }
}

pure page_type_byte(kind: PageKind) -> Int {
  match kind {
    InteriorIndex => 2
    InteriorTable => 5
    LeafIndex => 10
    LeafTable => 13
  }
}

pure table_local(usable_size: Int, payload_size: Int) -> Int {
  let max_local = usable_size - 35
  let min_local = ((usable_size - 12) * 32 / 255) - 23
  if payload_size <= max_local {
    return payload_size
  }
  let surplus = min_local + ((payload_size - min_local) % (usable_size - 4))
  if surplus <= max_local { surplus } else { min_local }
}

pure index_local(usable_size: Int, payload_size: Int) -> Int {
  let max_local = ((usable_size - 12) * 64 / 255) - 23
  let min_local = ((usable_size - 12) * 32 / 255) - 23
  if payload_size <= max_local {
    return payload_size
  }
  let surplus = min_local + ((payload_size - min_local) % (usable_size - 4))
  if surplus <= max_local { surplus } else { min_local }
}

pure validate_page_reference(reference: Int, page_number: Int, lock: Int, what: Str) -> Result[Unit, failure.DbError] {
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

pure decode_varint_at(data: Bytes, offset: Int, page_number: Int) -> Result[varint.DecodedVarint, failure.DbError] {
  if offset < 0 or offset >= data.len() {
    return Err(failure.DbError.Corrupt(page: page_number, message: "varint offset is outside the page"))
  }
  match varint.decode_at(data, offset) {
    Ok(decoded) => Ok(decoded)
    Err(_) => Err(failure.DbError.Corrupt(page: page_number, message: "truncated varint in page cell"))
  }
}

pure parse_table_leaf(data: Bytes, off: Int, page_number: Int, usable_size: Int, lock: Int) -> Result[ParsedCell, failure.DbError] {
  let payload = decode_varint_at(data, off, page_number)?
  let payload_size = payload.value
  if payload_size < 0 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "negative payload size in table leaf cell"))
  }
  let rowid = decode_varint_at(data, payload.next, page_number)?
  let local = table_local(usable_size, payload_size)
  let body_start = rowid.next
  if local < 0 or local > usable_size or body_start > usable_size - local {
    return Err(failure.DbError.Corrupt(page: page_number, message: "table leaf cell payload exceeds the page"))
  }
  let body_end = body_start + local
  var end = body_end
  var overflow: Int? = null
  if local < payload_size {
    if end > usable_size - 4 {
      return Err(failure.DbError.Corrupt(page: page_number, message: "table leaf overflow link exceeds the page"))
    }
    let next_page = read_u32(data, end) ?? 0
    validate_page_reference(next_page, page_number, lock, "table leaf overflow")?
    overflow = next_page
    end += 4
  }
  Ok(ParsedCell(
    cell: TableLeaf(TableLeafCell(
      rowid: rowid.value,
      payload_size: payload_size,
      local_payload: data[body_start..body_end],
      overflow_page: overflow,
    )),
    length: end - off,
  ))
}

pure parse_table_interior(data: Bytes, off: Int, page_number: Int, usable_size: Int, lock: Int) -> Result[ParsedCell, failure.DbError] {
  if off > usable_size - 4 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "table interior cell header exceeds the page"))
  }
  let left_child = read_u32(data, off) ?? 0
  validate_page_reference(left_child, page_number, lock, "table interior left child")?
  let key = decode_varint_at(data, off + 4, page_number)?
  Ok(ParsedCell(
    cell: TableInterior(TableInteriorCell(left_child: left_child, key: key.value)),
    length: key.next - off,
  ))
}

pure parse_index_leaf(data: Bytes, off: Int, page_number: Int, usable_size: Int, lock: Int) -> Result[ParsedCell, failure.DbError] {
  let payload = decode_varint_at(data, off, page_number)?
  let payload_size = payload.value
  if payload_size < 0 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "negative payload size in index leaf cell"))
  }
  let local = index_local(usable_size, payload_size)
  let body_start = payload.next
  if local < 0 or local > usable_size or body_start > usable_size - local {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index leaf cell payload exceeds the page"))
  }
  let body_end = body_start + local
  var end = body_end
  var overflow: Int? = null
  if local < payload_size {
    if end > usable_size - 4 {
      return Err(failure.DbError.Corrupt(page: page_number, message: "index leaf overflow link exceeds the page"))
    }
    let next_page = read_u32(data, end) ?? 0
    validate_page_reference(next_page, page_number, lock, "index leaf overflow")?
    overflow = next_page
    end += 4
  }
  Ok(ParsedCell(
    cell: IndexLeaf(IndexLeafCell(
      payload_size: payload_size,
      local_payload: data[body_start..body_end],
      overflow_page: overflow,
    )),
    length: end - off,
  ))
}

pure parse_index_interior(data: Bytes, off: Int, page_number: Int, usable_size: Int, lock: Int) -> Result[ParsedCell, failure.DbError] {
  if off > usable_size - 4 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index interior cell header exceeds the page"))
  }
  let left_child = read_u32(data, off) ?? 0
  validate_page_reference(left_child, page_number, lock, "index interior left child")?
  let payload = decode_varint_at(data, off + 4, page_number)?
  let payload_size = payload.value
  if payload_size < 0 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "negative payload size in index interior cell"))
  }
  let local = index_local(usable_size, payload_size)
  let body_start = payload.next
  if local < 0 or local > usable_size or body_start > usable_size - local {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index interior cell payload exceeds the page"))
  }
  let body_end = body_start + local
  var end = body_end
  var overflow: Int? = null
  if local < payload_size {
    if end > usable_size - 4 {
      return Err(failure.DbError.Corrupt(page: page_number, message: "index interior overflow link exceeds the page"))
    }
    let next_page = read_u32(data, end) ?? 0
    validate_page_reference(next_page, page_number, lock, "index interior overflow")?
    overflow = next_page
    end += 4
  }
  Ok(ParsedCell(
    cell: IndexInterior(IndexInteriorCell(
      left_child: left_child,
      payload_size: payload_size,
      local_payload: data[body_start..body_end],
      overflow_page: overflow,
    )),
    length: end - off,
  ))
}

pure encode_table_leaf_cell(cell: TableLeafCell, page_number: Int, usable_size: Int, lock: Int) -> Result[Bytes, failure.DbError] {
  let payload_size = cell.payload_size
  if payload_size < 0 {
    return Err(failure.DbError.Misuse(message: "negative payload size"))
  }
  let local = table_local(usable_size, payload_size)
  if cell.local_payload.len() != local {
    return Err(failure.DbError.Misuse(message: "table leaf local payload length does not match the overflow threshold"))
  }
  let needs_overflow = local < payload_size
  var overflow_value = 0
  if needs_overflow {
    if cell.overflow_page == null {
      return Err(failure.DbError.Misuse(message: "table leaf cell needs an overflow page number"))
    }
    overflow_value = cell.overflow_page ?? 0
    validate_encoded_reference(overflow_value, page_number, lock, "table leaf overflow")?
  } else if cell.overflow_page != null {
    return Err(failure.DbError.Misuse(message: "table leaf cell has an overflow page number for a local payload"))
  }
  var values: List[Int] = []
  for byte in varint.encode(payload_size) {
    values += [byte]
  }
  for byte in varint.encode(cell.rowid) {
    values += [byte]
  }
  for byte in cell.local_payload {
    values += [byte]
  }
  if needs_overflow {
    for byte in be_bytes(overflow_value, 4) {
      values += [byte]
    }
  }
  bytes_result(values)
}

pure encode_table_interior_cell(cell: TableInteriorCell, page_number: Int, lock: Int) -> Result[Bytes, failure.DbError] {
  validate_encoded_reference(cell.left_child, page_number, lock, "table interior left child")?
  var values: List[Int] = []
  for byte in be_bytes(cell.left_child, 4) {
    values += [byte]
  }
  for byte in varint.encode(cell.key) {
    values += [byte]
  }
  bytes_result(values)
}

pure encode_index_leaf_cell(cell: IndexLeafCell, page_number: Int, usable_size: Int, lock: Int) -> Result[Bytes, failure.DbError] {
  let payload_size = cell.payload_size
  if payload_size < 0 {
    return Err(failure.DbError.Misuse(message: "negative payload size"))
  }
  let local = index_local(usable_size, payload_size)
  if cell.local_payload.len() != local {
    return Err(failure.DbError.Misuse(message: "index leaf local payload length does not match the overflow threshold"))
  }
  let needs_overflow = local < payload_size
  var overflow_value = 0
  if needs_overflow {
    if cell.overflow_page == null {
      return Err(failure.DbError.Misuse(message: "index leaf cell needs an overflow page number"))
    }
    overflow_value = cell.overflow_page ?? 0
    validate_encoded_reference(overflow_value, page_number, lock, "index leaf overflow")?
  } else if cell.overflow_page != null {
    return Err(failure.DbError.Misuse(message: "index leaf cell has an overflow page number for a local payload"))
  }
  var values: List[Int] = []
  for byte in varint.encode(payload_size) {
    values += [byte]
  }
  for byte in cell.local_payload {
    values += [byte]
  }
  if needs_overflow {
    for byte in be_bytes(overflow_value, 4) {
      values += [byte]
    }
  }
  bytes_result(values)
}

pure encode_index_interior_cell(cell: IndexInteriorCell, page_number: Int, usable_size: Int, lock: Int) -> Result[Bytes, failure.DbError] {
  validate_encoded_reference(cell.left_child, page_number, lock, "index interior left child")?
  let payload_size = cell.payload_size
  if payload_size < 0 {
    return Err(failure.DbError.Misuse(message: "negative payload size"))
  }
  let local = index_local(usable_size, payload_size)
  if cell.local_payload.len() != local {
    return Err(failure.DbError.Misuse(message: "index interior local payload length does not match the overflow threshold"))
  }
  let needs_overflow = local < payload_size
  var overflow_value = 0
  if needs_overflow {
    if cell.overflow_page == null {
      return Err(failure.DbError.Misuse(message: "index interior cell needs an overflow page number"))
    }
    overflow_value = cell.overflow_page ?? 0
    validate_encoded_reference(overflow_value, page_number, lock, "index interior overflow")?
  } else if cell.overflow_page != null {
    return Err(failure.DbError.Misuse(message: "index interior cell has an overflow page number for a local payload"))
  }
  var values: List[Int] = []
  for byte in be_bytes(cell.left_child, 4) {
    values += [byte]
  }
  for byte in varint.encode(payload_size) {
    values += [byte]
  }
  for byte in cell.local_payload {
    values += [byte]
  }
  if needs_overflow {
    for byte in be_bytes(overflow_value, 4) {
      values += [byte]
    }
  }
  bytes_result(values)
}

pure validate_encoded_reference(reference: Int, page_number: Int, lock: Int, what: Str) -> Result[Unit, failure.DbError] {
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

pure read_u16(data: Bytes, offset: Int) -> Int? {
  if offset < 0 or offset > data.len() - 2 {
    return null
  }
  let high = data.byte_at(offset) ?? 0
  let low = data.byte_at(offset + 1) ?? 0
  high * 256 + low
}

pure read_u32(data: Bytes, offset: Int) -> Int? {
  if offset < 0 or offset > data.len() - 4 {
    return null
  }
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

pure bytes_of(values: List[Int]) -> Bytes {
  match bytes.from_ints(values) {
    Ok(buffer) => buffer
    Err(_) => bytes.from_text("")
  }
}

pure bytes_result(values: List[Int]) -> Result[Bytes, failure.DbError] {
  match bytes.from_ints(values) {
    Ok(buffer) => Ok(buffer)
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
}
