##! Index B-tree writer for ordinary indexes and WITHOUT ROWID tables. Entries stored in interior pages are real entries: insert compares keys with ordering.compare_index over the caller's KeyPart list including DESC and collations, delete of an interior entry replaces it with the predecessor from its left subtree, and split, borrow and merge move entries between pages and the parent interior page. The root page number never changes; splitting the root moves its content into a new child and writes an interior page at the root, and collapsing the root moves its only child's content into the root. Writers validate the path they touch: page kinds, depth over 20, cell pointer bounds, decoded record length and overflow links, local key order around the insertion or removal point and the leaf bounds it crosses, all Corrupt naming the page; a page read from the database file (not an in-memory overlay page) is validated over its whole image, all its records, key order and parent bounds before mutation; the structure walks validate every page. Overflow chains are allocated and freed with the entry that owns them.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.contracts.value
use src.storage.codec.ordering
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.space
use src.storage.tree.fast_page
use src.storage.tree.payload
use src.storage.tree.page_image
use src.storage.tree.source
use src.storage.tree.record_fast
use src.storage.tree.types as tree

const MAX_RECORD_BYTES = 9223372036854775807

type Payload = {payload_size: Int, local_payload: Bytes, overflow_page: Int?}
type InsertDone = {snapshot: page.Snapshot, has_split: Bool, split_left: Int, split_right: Int, promoted: Payload}
type NodeWrite = {snapshot: page.Snapshot, has_split: Bool, split_right: Int, promoted: Payload}
type Chain = {snapshot: page.Snapshot, first: Int}
type CellMade = {snapshot: page.Snapshot, payload: Payload}
type KeyBounds = {has_lo: Bool, lo: List[value.Value], has_hi: Bool, hi: List[value.Value]}
type ParentFix = {snapshot: page.Snapshot, cells: List[pagecodec.IndexInteriorCell], right: Int}
type StreamEntry = {payload: Payload, left_child: Int}

enum DeleteKind { Unchanged, Content, Gone }

type DeleteStep = {
  snapshot: page.Snapshot,
  removed: Bool,
  kind: DeleteKind,
  has_split: Bool,
  split_right: Int,
  promoted: Payload,
}

type Extracted = {
  snapshot: page.Snapshot,
  payload: Payload,
  values: List[value.Value],
  kind: DeleteKind,
  has_split: Bool,
  split_right: Int,
  promoted: Payload,
}

pure default_limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 0, sql_bytes: 0, expression_depth: 0, compound_terms: 0, columns: 0, parameters: 0, trigger_depth: 0, dirty_pages: 1000, sort_rows: 0)
}

pure no_values() -> List[value.Value] {
  []
}

pure root_bounds() -> KeyBounds {
  KeyBounds(has_lo: false, lo: no_values(), has_hi: false, hi: no_values())
}

pure zero_payload() -> Payload {
  Payload(payload_size: 0, local_payload: bytes.from_text(""), overflow_page: null)
}

pure leaf_payload(cell: pagecodec.IndexLeafCell) -> Payload {
  Payload(payload_size: cell.payload_size, local_payload: cell.local_payload, overflow_page: cell.overflow_page)
}

pure interior_payload(cell: pagecodec.IndexInteriorCell) -> Payload {
  Payload(payload_size: cell.payload_size, local_payload: cell.local_payload, overflow_page: cell.overflow_page)
}

pure to_leaf_cell(payload: Payload) -> pagecodec.IndexLeafCell {
  pagecodec.IndexLeafCell(payload_size: payload.payload_size, local_payload: payload.local_payload, overflow_page: payload.overflow_page)
}

pure to_interior_cell(left_child: Int, payload: Payload) -> pagecodec.IndexInteriorCell {
  pagecodec.IndexInteriorCell(left_child: left_child, payload_size: payload.payload_size, local_payload: payload.local_payload, overflow_page: payload.overflow_page)
}

pure leaf_page_content(cells: List[pagecodec.IndexLeafCell]) -> pagecodec.PageContent {
  var out: List[pagecodec.Cell] = []
  for cell in cells {
    out += [pagecodec.IndexLeaf(cell)]
  }
  pagecodec.PageContent(kind: pagecodec.LeafIndex, cells: out, right_child: null)
}

pure interior_page_content(cells: List[pagecodec.IndexInteriorCell], right: Int) -> pagecodec.PageContent {
  var out: List[pagecodec.Cell] = []
  for cell in cells {
    out += [pagecodec.IndexInterior(cell)]
  }
  pagecodec.PageContent(kind: pagecodec.InteriorIndex, cells: out, right_child: right)
}

pure empty_leaf_content() -> pagecodec.PageContent {
  pagecodec.PageContent(kind: pagecodec.LeafIndex, cells: [], right_child: null)
}

pure page_content(decoded: pagecodec.BTreePage) -> pagecodec.PageContent {
  pagecodec.PageContent(kind: decoded.kind, cells: decoded.cells, right_child: decoded.right_child)
}

pure check_arguments(keys: List[ordering.KeyPart], values: List[value.Value]) -> Result[Unit, failure.DbError] {
  if keys.len() == 0 {
    return Err(failure.DbError.Mismatch(message: "index key needs at least one key part"))
  }
  if values.len() < keys.len() {
    return Err(failure.DbError.Mismatch(message: f"index record has {values.len()} values, fewer than {keys.len()} key parts"))
  }
  Ok(())
}

## Allocates one page and writes an empty index leaf root there, returning the next snapshot and the root page number.
export proc create_root(snapshot: page.Snapshot, limits: transaction.Limits = default_limits()) -> Result[page.Allocated, failure.DbError] {
  let allocated = space.allocate(snapshot, limits)?
  let written = write_page(allocated.snapshot, allocated.page, empty_leaf_content(), limits)?
  Ok(page.Allocated(snapshot: written, page: allocated.page))
}

## Inserts values into the index b-tree at root, replacing an existing entry whose first keys.len() values compare equal. Returns the next snapshot; root stays the same page number.
export proc insert(snapshot: page.Snapshot, root: Int, keys: List[ordering.KeyPart], values: List[value.Value], limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  check_arguments(keys, values)?
  let done = insert_into(snapshot, root, keys, values, root_bounds(), 1, limits)?
  if !done.has_split { return Ok(done.snapshot) }
  promote_root_split(done.snapshot, root, done.split_right, done.promoted, limits)
}

## Deletes the entry whose first keys.len() values compare equal to the key values from the index b-tree at root. Returns the next snapshot unchanged when the entry is absent.
export proc delete(snapshot: page.Snapshot, root: Int, keys: List[ordering.KeyPart], values: List[value.Value], limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  check_arguments(keys, values)?
  let step = delete_from(snapshot, root, keys, values, true, 1, root_bounds(), limits)?
  if !step.removed { return Ok(step.snapshot) }
  match step.kind {
    Unchanged => Ok(step.snapshot)
    Content => {
      if !step.has_split { return Ok(step.snapshot) }
      promote_root_split(step.snapshot, root, step.split_right, step.promoted, limits)
    }
    Gone => {
      let decoded = read_decoded(step.snapshot, root)?
      match decoded.kind {
        pagecodec.LeafIndex => Ok(step.snapshot)
        else => collapse_root(step.snapshot, root, limits)
      }
    }
  }
}

proc check_child(snapshot: page.Snapshot, parent: Int, child: Int, message: Str) -> Result[Unit, failure.DbError] {
  if child < 2 or child > snapshot.page_count or child == parent or pagecodec.is_lock_byte_page(child, snapshot.format.page_size) {
    return Err(failure.DbError.Corrupt(page: parent, message: message))
  }
  Ok(())
}

proc collapse_root(snapshot: page.Snapshot, root: Int, limits: transaction.Limits) -> Result[page.Snapshot, failure.DbError] {
  let decoded = read_decoded(snapshot, root)?
  match decoded.kind {
    pagecodec.InteriorIndex => {
      if decoded.cells.len() != 0 {
        return Err(failure.DbError.Corrupt(page: root, message: "index root collapse expects an empty interior root"))
      }
      let child = decoded.right_child ?? 0
      check_child(snapshot, root, child, f"index root collapse child page {child} is invalid")?
      let child_decoded = read_decoded(snapshot, child)?
      let child_ok = match child_decoded.kind {
        pagecodec.LeafIndex => true
        pagecodec.InteriorIndex => true
        else => false
      }
      if !child_ok {
        return Err(failure.DbError.Corrupt(page: child, message: f"page {child} is not an index b-tree page"))
      }
      let content = page_content(child_decoded)
      let moved = write_page(snapshot, root, content, limits)?
      space.free(moved, child, limits)
    }
    else => Err(failure.DbError.Corrupt(page: root, message: "index root collapse expects an empty interior root"))
  }
}

## Frees every page below root and every overflow page in the tree, then writes an empty index leaf page at root. Root stays the same page number.
export proc clear(snapshot: page.Snapshot, root: Int, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  let pages = collect_tree_pages(snapshot, root)?
  var current = snapshot
  for number in pages {
    if number != root {
      current = space.free(current, number, limits)?
    }
  }
  write_page(current, root, empty_leaf_content(), limits)
}

proc promote_root_split(snapshot: page.Snapshot, root: Int, split_right: Int, promoted: Payload, limits: transaction.Limits) -> Result[page.Snapshot, failure.DbError] {
  if split_right == root or split_right < 2 or split_right > snapshot.page_count or pagecodec.is_lock_byte_page(split_right, snapshot.format.page_size) {
    return Err(failure.DbError.Corrupt(page: root, message: f"index root split names invalid right page {split_right}"))
  }
  let left_content = page_content(read_decoded(snapshot, root)?)
  let allocated = space.allocate(snapshot, limits)?
  let moved = write_page(allocated.snapshot, allocated.page, left_content, limits)?
  var cells: List[pagecodec.Cell] = [pagecodec.IndexInterior(to_interior_cell(allocated.page, promoted))]
  let root_content = pagecodec.PageContent(kind: pagecodec.InteriorIndex, cells: cells, right_child: split_right)
  write_page(moved, root, root_content, limits)
}

proc read_decoded(snapshot: page.Snapshot, number: Int) -> Result[pagecodec.BTreePage, failure.DbError] {
  let image = source.read_page(snapshot, number)?
  pagecodec.decode(image, number, snapshot.format.usable_size)
}

proc write_page(snapshot: page.Snapshot, number: Int, content: pagecodec.PageContent, limits: transaction.Limits) -> Result[page.Snapshot, failure.DbError] {
  var prefix: Bytes? = null
  if number == 1 {
    let head = source.read_page(snapshot, 1)?
    prefix = head[..100]
  }
  let encoded = page_image.encode(content, number, snapshot.format.page_size, snapshot.format.usable_size, prefix)?
  space.put_page(snapshot, number, encoded, limits)
}

proc decode_cell(snapshot: page.Snapshot, page_number: Int, payload_ref: Payload, keys: List[ordering.KeyPart]) -> Result[List[value.Value], failure.DbError] {
  let full = payload.assemble_payload(snapshot, page_number, payload_ref.payload_size, payload_ref.local_payload, payload_ref.overflow_page, MAX_RECORD_BYTES)?
  match record_fast.decode(full) {
    Ok(values) => {
      if values.len() < keys.len() {
        return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {values.len()} values, fewer than {keys.len()} key parts"))
      }
      Ok(values)
    }
    Err(failure.DbError.Corrupt {message, ..}) => Err(failure.DbError.Corrupt(page: page_number, message: message))
    Err(other) => Err(other)
  }
}

proc decode_cell_prefix(snapshot: page.Snapshot, page_number: Int, payload_ref: Payload, keys: List[ordering.KeyPart]) -> Result[List[value.Value], failure.DbError] {
  let full = payload.assemble_payload(snapshot, page_number, payload_ref.payload_size, payload_ref.local_payload, payload_ref.overflow_page, MAX_RECORD_BYTES)?
  match record_fast.decode_prefix(full, keys.len()) {
    Ok(values) => {
      if values.len() < keys.len() {
        return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {values.len()} values, fewer than {keys.len()} key parts"))
      }
      Ok(values)
    }
    Err(failure.DbError.Corrupt {message, ..}) => Err(failure.DbError.Corrupt(page: page_number, message: message))
    Err(other) => Err(other)
  }
}

proc compare_records(left: List[value.Value], right: List[value.Value], keys: List[ordering.KeyPart], page_number: Int) -> Result[Int, failure.DbError] {
  let prefix = keys.len()
  if left.len() < prefix or right.len() < prefix {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index records do not match the key parts"))
  }
  var i = 0
  while i < prefix {
    let part = keys[i]
    let a = left[i]
    let b = right[i]
    var order = 0
    match a {
      value.SqlNull => match b {
        value.SqlNull => order = 0,
        else => order = -1,
      },
      value.SqlInt(ai) => match b {
        value.SqlInt(bi) => order = if ai < bi { -1 } else if ai > bi { 1 } else { 0 },
        value.SqlReal(_) => order = ordering.compare_values(a, b, part.collation),
        value.SqlNull => order = 1,
        else => order = -1,
      },
      value.SqlReal(ar) => match b {
        value.SqlReal(br) => if ar != ar or br != br { order = ordering.compare_values(a, b, part.collation) } else { order = if ar < br { -1 } else if ar > br { 1 } else { 0 } },
        value.SqlInt(_) => order = ordering.compare_values(a, b, part.collation),
        value.SqlNull => order = 1,
        else => order = -1,
      },
      value.SqlText(at) => match b {
        value.SqlText(bt) => order = ordering.compare_text(at, bt, part.collation),
        value.SqlNull => order = 1,
        value.SqlBlob(_) => order = -1,
        else => order = 1,
      },
      value.SqlBlob(_) => order = ordering.compare_values(a, b, part.collation),
    }
    if order != 0 {
      if part.descending { return Ok(0 - order) }
      return Ok(order)
    }
    i += 1
  }
  Ok(0)
}

proc validate_records(records: List[List[value.Value]], keys: List[ordering.KeyPart], bounds: KeyBounds, page_number: Int) -> Result[Unit, failure.DbError] {
  if records.len() == 0 and (bounds.has_lo or bounds.has_hi) {
    return Err(failure.DbError.Corrupt(page: page_number, message: "empty index leaf is not the root"))
  }
  for i in range(records.len()) {
    if i > 0 {
      let order = compare_records(records[i - 1], records[i], keys, page_number)?
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are not strictly increasing"))
      }
    }
  }
  if records.len() > 0 {
    if bounds.has_lo {
      let order = compare_records(records[0], bounds.lo, keys, page_number)?
      if order <= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are at or below the parent lower bound"))
      }
    }
    if bounds.has_hi {
      let order = compare_records(records[records.len() - 1], bounds.hi, keys, page_number)?
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are at or above the parent upper bound"))
      }
    }
  }
  Ok(())
}

proc leaf_cells_of(cells: List[pagecodec.Cell], number: Int) -> Result[List[pagecodec.IndexLeafCell], failure.DbError] {
  var out: List[pagecodec.IndexLeafCell] = []
  for cell in cells {
    match cell {
      pagecodec.IndexLeaf(c) => out += [c]
      else => return Err(failure.DbError.Corrupt(page: number, message: "expected an index leaf cell"))
    }
  }
  Ok(out)
}

proc interior_cells_of(cells: List[pagecodec.Cell], number: Int) -> Result[List[pagecodec.IndexInteriorCell], failure.DbError] {
  var out: List[pagecodec.IndexInteriorCell] = []
  for cell in cells {
    match cell {
      pagecodec.IndexInterior(c) => out += [c]
      else => return Err(failure.DbError.Corrupt(page: number, message: "expected an index interior cell"))
    }
  }
  Ok(out)
}

proc leaf_records(snapshot: page.Snapshot, number: Int, cells: List[pagecodec.IndexLeafCell], keys: List[ordering.KeyPart], bounds: KeyBounds) -> Result[List[List[value.Value]], failure.DbError] {
  var records: List[List[value.Value]] = []
  for cell in cells {
    let record_values = decode_cell(snapshot, number, leaf_payload(cell), keys)?
    records += [record_values]
  }
  validate_records(records, keys, bounds, number)?
  Ok(records)
}

proc interior_records(snapshot: page.Snapshot, number: Int, cells: List[pagecodec.IndexInteriorCell], keys: List[ordering.KeyPart], bounds: KeyBounds) -> Result[List[List[value.Value]], failure.DbError] {
  var records: List[List[value.Value]] = []
  for cell in cells {
    let record_values = decode_cell(snapshot, number, interior_payload(cell), keys)?
    records += [record_values]
  }
  validate_records(records, keys, bounds, number)?
  Ok(records)
}

proc make_payload_cell(snapshot: page.Snapshot, values: List[value.Value], limits: transaction.Limits) -> Result[CellMade, failure.DbError] {
  let encoded = record.encode(values)?
  let usable = snapshot.format.usable_size
  let payload_size = encoded.len()
  let local_len = pagecodec.index_local_length(usable, payload_size)?
  if local_len < payload_size {
    let overflow = write_overflow(snapshot, encoded[local_len..], limits)?
    let first: Int? = overflow.first
    return Ok(CellMade(snapshot: overflow.snapshot, payload: Payload(payload_size: payload_size, local_payload: encoded[..local_len], overflow_page: first)))
  }
  let none: Int? = null
  Ok(CellMade(snapshot: snapshot, payload: Payload(payload_size: payload_size, local_payload: encoded, overflow_page: none)))
}

proc write_overflow(snapshot: page.Snapshot, tail: Bytes, limits: transaction.Limits) -> Result[Chain, failure.DbError] {
  let usable = snapshot.format.usable_size
  let page_size = snapshot.format.page_size
  let capacity = usable - 4
  let count = (tail.len() + capacity - 1) / capacity
  var current = snapshot
  var pages: List[Int] = []
  for _ in range(count) {
    let allocated = space.allocate(current, limits)?
    current = allocated.snapshot
    pages += [allocated.page]
  }
  for i in range(count) {
    let start = i * capacity
    var end = start + capacity
    if end > tail.len() {
      end = tail.len()
    }
    let next = if i + 1 < count { pages[i + 1] } else { 0 }
    let overflow = pagecodec.OverflowPage(next_page: next, data: tail[start..end])
    let image = pagecodec.encode_overflow_page(overflow, pages[i], page_size, usable)?
    current = space.put_page(current, pages[i], image, limits)?
  }
  Ok(Chain(snapshot: current, first: pages[0]))
}

proc free_overflow(snapshot: page.Snapshot, first: Int, limits: transaction.Limits) -> Result[page.Snapshot, failure.DbError] {
  let usable = snapshot.format.usable_size
  var pages: List[Int] = []
  var seen: Map[Bool] = {}
  var next = first
  while next != 0 {
    if next < 2 or next > snapshot.page_count {
      return Err(failure.DbError.Corrupt(page: next, message: f"overflow page {next} is outside 2..{snapshot.page_count}"))
    }
    let key = f"{next}"
    if seen.get(key) is Ok(_) {
      return Err(failure.DbError.Corrupt(page: next, message: f"overflow chain revisits page {next}"))
    }
    seen[key] = true
    let image = source.read_page(snapshot, next)?
    let decoded = pagecodec.decode_overflow_page(image, next, usable)?
    pages += [next]
    next = decoded.next_page
  }
  var current = snapshot
  for number in pages {
    current = space.free(current, number, limits)?
  }
  Ok(current)
}

pure varint_len(value: Int) -> Int {
  if value.word_shr(56) != 0 { return 9 }
  if value < 128 { return 1 }
  if value < 16384 { return 2 }
  if value < 2097152 { return 3 }
  if value < 268435456 { return 4 }
  if value < 34359738368 { return 5 }
  if value < 4398046511104 { return 6 }
  if value < 562949953421312 { return 7 }
  if value < 72057594037927936 { return 8 }
  9
}

pure padded_cell_size(raw: Int) -> Int {
  if raw < 4 { 4 } else { raw }
}

pure leaf_cell_size(cell: pagecodec.IndexLeafCell) -> Int {
  var raw = varint_len(cell.payload_size) + cell.local_payload.len()
  if cell.overflow_page != null {
    raw += 4
  }
  padded_cell_size(raw)
}

pure interior_cell_size(cell: pagecodec.IndexInteriorCell) -> Int {
  var raw = 4 + varint_len(cell.payload_size) + cell.local_payload.len()
  if cell.overflow_page != null {
    raw += 4
  }
  padded_cell_size(raw)
}

pure leaf_sizes(cells: List[pagecodec.IndexLeafCell]) -> List[Int] {
  var out: List[Int] = []
  for cell in cells {
    out += [leaf_cell_size(cell)]
  }
  out
}

pure interior_sizes(cells: List[pagecodec.IndexInteriorCell]) -> List[Int] {
  var out: List[Int] = []
  for cell in cells {
    out += [interior_cell_size(cell)]
  }
  out
}

pure fits(sizes: List[Int], header_offset: Int, header_size: Int, usable: Int) -> Bool {
  var total = 0
  for size in sizes {
    total += size
  }
  header_offset + header_size + sizes.len() * 2 + total <= usable
}

pure split_index_leaf(sizes: List[Int], header_offset: Int, usable: Int) -> Int {
  let n = sizes.len()
  if n < 3 { return -1 }
  var total = 0
  for size in sizes {
    total += size
  }
  var best = -1
  var best_diff = 0
  var prefix = 0
  for m in range(1, n - 1) {
    prefix += sizes[m - 1]
    let left_need = header_offset + 8 + m * 2 + prefix
    let right_need = 8 + (n - 1 - m) * 2 + (total - prefix - sizes[m])
    if left_need <= usable and right_need <= usable {
      var diff = left_need - right_need
      if diff < 0 { diff = -diff }
      if best == -1 or diff < best_diff {
        best = m
        best_diff = diff
      }
    }
  }
  best
}

pure split_index_interior(sizes: List[Int], header_offset: Int, usable: Int) -> Int {
  let n = sizes.len()
  if n < 3 { return -1 }
  var total = 0
  for size in sizes {
    total += size
  }
  var best = -1
  var best_diff = 0
  var prefix = 0
  for m in range(1, n - 1) {
    prefix += sizes[m - 1]
    let left_need = header_offset + 12 + m * 2 + prefix
    let right_need = 12 + (n - 1 - m) * 2 + (total - prefix - sizes[m])
    if left_need <= usable and right_need <= usable {
      var diff = left_need - right_need
      if diff < 0 { diff = -diff }
      if best == -1 or diff < best_diff {
        best = m
        best_diff = diff
      }
    }
  }
  best
}

proc write_or_split_leaf(snapshot: page.Snapshot, number: Int, cells: List[pagecodec.IndexLeafCell], limits: transaction.Limits) -> Result[NodeWrite, failure.DbError] {
  let sizes = leaf_sizes(cells)
  let usable = snapshot.format.usable_size
  let offset = pagecodec.header_offset(number)
  if fits(sizes, offset, 8, usable) {
    let written = write_page(snapshot, number, leaf_page_content(cells), limits)?
    return Ok(NodeWrite(snapshot: written, has_split: false, split_right: 0, promoted: zero_payload()))
  }
  let n = cells.len()
  let m = split_index_leaf(sizes, offset, usable)
  if m < 0 {
    return Err(failure.DbError.TooBig(message: "index leaf page cannot split into two non-empty pages"))
  }
  var left: List[pagecodec.IndexLeafCell] = []
  var right: List[pagecodec.IndexLeafCell] = []
  for i in range(n) {
    if i < m {
      left += [cells[i]]
    } else if i > m {
      right += [cells[i]]
    }
  }
  let promoted = leaf_payload(cells[m])
  let written_left = write_page(snapshot, number, leaf_page_content(left), limits)?
  let allocated = space.allocate(written_left, limits)?
  let written_right = write_page(allocated.snapshot, allocated.page, leaf_page_content(right), limits)?
  Ok(NodeWrite(snapshot: written_right, has_split: true, split_right: allocated.page, promoted: promoted))
}

proc write_or_split_interior(snapshot: page.Snapshot, number: Int, cells: List[pagecodec.IndexInteriorCell], right: Int, limits: transaction.Limits) -> Result[NodeWrite, failure.DbError] {
  let sizes = interior_sizes(cells)
  let usable = snapshot.format.usable_size
  let offset = pagecodec.header_offset(number)
  if fits(sizes, offset, 12, usable) {
    let written = write_page(snapshot, number, interior_page_content(cells, right), limits)?
    return Ok(NodeWrite(snapshot: written, has_split: false, split_right: 0, promoted: zero_payload()))
  }
  let n = cells.len()
  let m = split_index_interior(sizes, offset, usable)
  if m < 0 {
    return Err(failure.DbError.TooBig(message: "interior index page cannot split into two non-empty pages"))
  }
  var left: List[pagecodec.IndexInteriorCell] = []
  var right_cells: List[pagecodec.IndexInteriorCell] = []
  for i in range(n) {
    if i < m {
      left += [cells[i]]
    } else if i > m {
      right_cells += [cells[i]]
    }
  }
  let promoted = interior_payload(cells[m])
  let left_right = cells[m].left_child
  let written_left = write_page(snapshot, number, interior_page_content(left, left_right), limits)?
  let allocated = space.allocate(written_left, limits)?
  let written_right = write_page(allocated.snapshot, allocated.page, interior_page_content(right_cells, right), limits)?
  Ok(NodeWrite(snapshot: written_right, has_split: true, split_right: allocated.page, promoted: promoted))
}

proc validate_external_index_page(snapshot: page.Snapshot, number: Int, raw: fast_page.RawPage, keys: List[ordering.KeyPart], bounds: KeyBounds) -> Result[Unit, failure.DbError] {
  let decoded = pagecodec.decode(raw.image, number, snapshot.format.usable_size)?
  match decoded.kind {
    pagecodec.LeafIndex => {
      let cells = leaf_cells_of(decoded.cells, number)?
      let _ = leaf_records(snapshot, number, cells, keys, bounds)?
    },
    pagecodec.InteriorIndex => {
      let cells = interior_cells_of(decoded.cells, number)?
      let _ = interior_records(snapshot, number, cells, keys, bounds)?
    },
    else => return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not an index b-tree page")),
  }
  Ok(())
}

proc insert_into(snapshot: page.Snapshot, number: Int, keys: List[ordering.KeyPart], values: List[value.Value], bounds: KeyBounds, depth: Int, limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  if depth > tree.max_depth() {
    return Err(failure.DbError.Corrupt(page: number, message: f"index tree depth exceeds {tree.max_depth()}"))
  }
  let raw = fast_page.read(snapshot, number)?
  if !raw.internal {
    validate_external_index_page(snapshot, number, raw, keys, bounds)?
  }
  match raw.kind {
    pagecodec.LeafIndex => insert_leaf(raw, snapshot, number, keys, values, bounds, limits)
    pagecodec.InteriorIndex => insert_interior(raw, snapshot, number, keys, values, bounds, depth, limits)
    else => Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not an index b-tree page"))
  }
}

proc leaf_record_at(snapshot: page.Snapshot, number: Int, raw: fast_page.RawPage, index: Int, keys: List[ordering.KeyPart]) -> Result[List[value.Value], failure.DbError] {
  let off = raw.offsets[index]
  if off < 0 or off >= raw.usable_size {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "varint offset is outside the page"))
  }
  let b0 = raw.image.byte_at(off) ?? 0
  if b0 < 128 {
    let local = fast_page.index_local_len(raw.usable_size, b0)
    let body_start = off + 1
    if local == b0 and body_start + local <= raw.usable_size {
      let payload_bytes = raw.image[body_start..body_start + local]
      match record_fast.decode_prefix(payload_bytes, keys.len()) {
        Ok(values) => {
          if values.len() < keys.len() {
            return Err(failure.DbError.Corrupt(page: number, message: f"index record has {values.len()} values, fewer than {keys.len()} key parts"))
          }
          return Ok(values)
        },
        Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: number, message: message)) },
        Err(other) => { return Err(other) },
      }
    }
  }
  let cell = fast_page.index_leaf_cell(raw, index)?
  decode_cell_prefix(snapshot, number, leaf_payload(cell), keys)
}

proc interior_record_at(snapshot: page.Snapshot, number: Int, raw: fast_page.RawPage, index: Int, keys: List[ordering.KeyPart]) -> Result[List[value.Value], failure.DbError] {
  let cell = fast_page.index_interior_cell(raw, index)?
  if cell.overflow_page == null and cell.local_payload.len() == cell.payload_size {
    match record_fast.decode_prefix(cell.local_payload, keys.len()) {
      Ok(values) => {
        if values.len() < keys.len() {
          return Err(failure.DbError.Corrupt(page: number, message: f"index record has {values.len()} values, fewer than {keys.len()} key parts"))
        }
        return Ok(values)
      },
      Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: number, message: message)) },
      Err(other) => { return Err(other) },
    }
  }
  decode_cell_prefix(snapshot, number, interior_payload(cell), keys)
}

proc check_existing_local(number: Int, keys: List[ordering.KeyPart], bounds: KeyBounds, count: Int, first: List[value.Value]?, last: List[value.Value]?, before: List[value.Value]?, after: List[value.Value]?) -> Result[Unit, failure.DbError] {
  if count == 0 and (bounds.has_lo or bounds.has_hi) {
    return Err(failure.DbError.Corrupt(page: number, message: "empty index leaf is not the root"))
  }
  let first_opt = first
  if first_opt != null and bounds.has_lo {
    let first_record = first_opt ?? []
    let order = compare_records(first_record, bounds.lo, keys, number)?
    if order <= 0 {
      return Err(failure.DbError.Corrupt(page: number, message: "index keys are at or below the parent lower bound"))
    }
  }
  let last_opt = last
  if last_opt != null and bounds.has_hi {
    let last_record = last_opt ?? []
    let order = compare_records(last_record, bounds.hi, keys, number)?
    if order >= 0 {
      return Err(failure.DbError.Corrupt(page: number, message: "index keys are at or above the parent upper bound"))
    }
  }
  let before_opt = before
  let after_opt = after
  if before_opt != null and after_opt != null {
    let left_record = before_opt ?? []
    let right_record = after_opt ?? []
    let order = compare_records(left_record, right_record, keys, number)?
    if order >= 0 {
      return Err(failure.DbError.Corrupt(page: number, message: "index keys are not strictly increasing"))
    }
  }
  Ok(())
}

proc check_page_local(number: Int, keys: List[ordering.KeyPart], values: List[value.Value], bounds: KeyBounds, count: Int, first: List[value.Value]?, last: List[value.Value]?, before: List[value.Value]?, after: List[value.Value]?) -> Result[Unit, failure.DbError] {
  if bounds.has_lo {
    let order = compare_records(values, bounds.lo, keys, number)?
    if order <= 0 {
      return Err(failure.DbError.Corrupt(page: number, message: "index keys are at or below the parent lower bound"))
    }
  }
  if bounds.has_hi {
    let order = compare_records(values, bounds.hi, keys, number)?
    if order >= 0 {
      return Err(failure.DbError.Corrupt(page: number, message: "index keys are at or above the parent upper bound"))
    }
  }
  check_existing_local(number, keys, bounds, count, first, last, before, after)
}

proc insert_leaf(raw: fast_page.RawPage, snapshot: page.Snapshot, number: Int, keys: List[ordering.KeyPart], values: List[value.Value], bounds: KeyBounds, limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  let n = raw.offsets.len()
  var lo = 0
  var hi = n
  while lo < hi {
    let mid = (lo + hi) / 2
    let record = leaf_record_at(snapshot, number, raw, mid, keys)?
    let order = compare_records(record, values, keys, number)?
    if order < 0 { lo = mid + 1 } else { hi = mid }
  }
  let position = lo
  var equal = false
  var position_record: List[value.Value] = []
  if position < n {
    let found_record = leaf_record_at(snapshot, number, raw, position, keys)?
    position_record = found_record
    equal = compare_records(found_record, values, keys, number)? == 0
  }
  var first_record: List[value.Value]? = null
  if bounds.has_lo and n > 0 {
    if position == 0 and position < n { first_record = position_record } else { first_record = leaf_record_at(snapshot, number, raw, 0, keys)? }
  }
  var last_record: List[value.Value]? = null
  if bounds.has_hi and n > 0 {
    if position == n - 1 and position < n { last_record = position_record } else { last_record = leaf_record_at(snapshot, number, raw, n - 1, keys)? }
  }
  var before_record: List[value.Value]? = null
  var after_record: List[value.Value]? = null
  if n > 1 {
    if position > 0 and position < n {
      before_record = leaf_record_at(snapshot, number, raw, position - 1, keys)?
      after_record = position_record
    } else if position >= n {
      before_record = leaf_record_at(snapshot, number, raw, n - 2, keys)?
      if n - 1 == position { after_record = position_record } else { after_record = leaf_record_at(snapshot, number, raw, n - 1, keys)? }
    } else {
      before_record = position_record
      after_record = leaf_record_at(snapshot, number, raw, 1, keys)?
    }
  }
  check_page_local(number, keys, values, bounds, n, first_record, last_record, before_record, after_record)?
  var current = snapshot
  if equal and position < n {
    let old_cell = fast_page.index_leaf_cell(raw, position)?
    if old_cell.overflow_page != null {
      current = free_overflow(current, old_cell.overflow_page ?? 0, limits)?
    }
  }
  let made = make_payload_cell(current, values, limits)?
  let fresh = to_leaf_cell(made.payload)
  current = made.snapshot
  let prefix = fast_page.header_prefix(current, number)?
  let encoded_opt = fast_page.encode_index_leaf_updated(raw, number, snapshot.format.page_size, snapshot.format.usable_size, prefix, position, equal, made.payload.payload_size, made.payload.local_payload, made.payload.overflow_page)?
  if encoded_opt != null {
    let encoded = encoded_opt ?? b""
    let next = space.put_page(current, number, encoded, limits)?
    return Ok(InsertDone(snapshot: next, has_split: false, split_left: 0, split_right: 0, promoted: zero_payload()))
  }
  var updated: List[pagecodec.IndexLeafCell] = []
  for i in range(n) {
    if i == position {
      updated += [fresh]
      if !equal {
        updated += [fast_page.index_leaf_cell(raw, i)?]
      }
    } else {
      updated += [fast_page.index_leaf_cell(raw, i)?]
    }
  }
  if position == n {
    updated += [fresh]
  }
  let written = write_or_split_leaf(current, number, updated, limits)?
  if !written.has_split {
    return Ok(InsertDone(snapshot: written.snapshot, has_split: false, split_left: 0, split_right: 0, promoted: zero_payload()))
  }
  Ok(InsertDone(snapshot: written.snapshot, has_split: true, split_left: number, split_right: written.split_right, promoted: written.promoted))
}

proc insert_interior(raw: fast_page.RawPage, snapshot: page.Snapshot, number: Int, keys: List[ordering.KeyPart], values: List[value.Value], bounds: KeyBounds, depth: Int, limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  let n = raw.offsets.len()
  let right = raw.right_child ?? 0
  if right <= 0 {
    return Err(failure.DbError.Corrupt(page: number, message: "interior index page has no right child"))
  }
  var lo = 0
  var hi = n
  while lo < hi {
    let mid = (lo + hi) / 2
    let record = interior_record_at(snapshot, number, raw, mid, keys)?
    let order = compare_records(record, values, keys, number)?
    if order < 0 { lo = mid + 1 } else { hi = mid }
  }
  let j = lo
  var equal = false
  if j < n {
    let found_record = interior_record_at(snapshot, number, raw, j, keys)?
    equal = compare_records(found_record, values, keys, number)? == 0
  }
  var first_record: List[value.Value]? = null
  var last_record: List[value.Value]? = null
  if n > 0 {
    first_record = interior_record_at(snapshot, number, raw, 0, keys)?
    last_record = interior_record_at(snapshot, number, raw, n - 1, keys)?
  }
  var before_record: List[value.Value]? = null
  var after_record: List[value.Value]? = null
  if j > 0 and j < n {
    before_record = interior_record_at(snapshot, number, raw, j - 1, keys)?
    after_record = interior_record_at(snapshot, number, raw, j, keys)?
  } else if j >= n and n > 1 {
    before_record = interior_record_at(snapshot, number, raw, n - 2, keys)?
    after_record = interior_record_at(snapshot, number, raw, n - 1, keys)?
  } else if j == 0 and n > 1 {
    before_record = interior_record_at(snapshot, number, raw, 0, keys)?
    after_record = interior_record_at(snapshot, number, raw, 1, keys)?
  }
  check_page_local(number, keys, values, bounds, n, first_record, last_record, before_record, after_record)?
  if equal {
    let old_cell = fast_page.index_interior_cell(raw, j)?
    var current = snapshot
    if old_cell.overflow_page != null {
      current = free_overflow(current, old_cell.overflow_page ?? 0, limits)?
    }
    let made = make_payload_cell(current, values, limits)?
    var updated: List[pagecodec.IndexInteriorCell] = []
    for i in range(n) {
      if i == j {
        updated += [to_interior_cell(old_cell.left_child, made.payload)]
      } else {
        updated += [fast_page.index_interior_cell(raw, i)?]
      }
    }
    let written = write_or_split_interior(made.snapshot, number, updated, right, limits)?
    if !written.has_split {
      return Ok(InsertDone(snapshot: written.snapshot, has_split: false, split_left: 0, split_right: 0, promoted: zero_payload()))
    }
    return Ok(InsertDone(snapshot: written.snapshot, has_split: true, split_left: number, split_right: written.split_right, promoted: written.promoted))
  }
  var child = right
  if j < n {
    let child_cell = fast_page.index_interior_cell(raw, j)?
    child = child_cell.left_child
  }
  var child_bounds = bounds
  if j > 0 {
    let prev_record = interior_record_at(snapshot, number, raw, j - 1, keys)?
    child_bounds = KeyBounds(has_lo: true, lo: prev_record, has_hi: child_bounds.has_hi, hi: child_bounds.hi)
  }
  if j < n {
    let next_record = interior_record_at(snapshot, number, raw, j, keys)?
    child_bounds = KeyBounds(has_lo: child_bounds.has_lo, lo: child_bounds.lo, has_hi: true, hi: next_record)
  }
  let done = insert_into(snapshot, child, keys, values, child_bounds, depth + 1, limits)?
  if !done.has_split {
    return Ok(InsertDone(snapshot: done.snapshot, has_split: false, split_left: 0, split_right: 0, promoted: zero_payload()))
  }
  if done.split_left != child {
    return Err(failure.DbError.Corrupt(page: number, message: "index child split reports a different left page"))
  }
  var updated: List[pagecodec.IndexInteriorCell] = []
  var new_right = right
  if j < n {
    for i in range(n) {
      if i == j {
        updated += [to_interior_cell(done.split_left, done.promoted)]
        updated += [to_interior_cell(done.split_right, interior_payload(fast_page.index_interior_cell(raw, i)?))]
      } else {
        updated += [fast_page.index_interior_cell(raw, i)?]
      }
    }
  } else {
    for i in range(n) {
      updated += [fast_page.index_interior_cell(raw, i)?]
    }
    updated += [to_interior_cell(done.split_left, done.promoted)]
    new_right = done.split_right
  }
  let written = write_or_split_interior(done.snapshot, number, updated, new_right, limits)?
  if !written.has_split {
    return Ok(InsertDone(snapshot: written.snapshot, has_split: false, split_left: 0, split_right: 0, promoted: zero_payload()))
  }
  Ok(InsertDone(snapshot: written.snapshot, has_split: true, split_left: number, split_right: written.split_right, promoted: written.promoted))
}

proc delete_from(snapshot: page.Snapshot, number: Int, keys: List[ordering.KeyPart], values: List[value.Value], is_root: Bool, depth: Int, bounds: KeyBounds, limits: transaction.Limits) -> Result[DeleteStep, failure.DbError] {
  if depth > tree.max_depth() {
    return Err(failure.DbError.Corrupt(page: number, message: f"index tree depth exceeds {tree.max_depth()}"))
  }
  let raw = fast_page.read(snapshot, number)?
  if !raw.internal {
    validate_external_index_page(snapshot, number, raw, keys, bounds)?
  }
  match raw.kind {
    pagecodec.LeafIndex => delete_leaf_fast(raw, snapshot, number, keys, values, is_root, bounds, limits)
    pagecodec.InteriorIndex => delete_interior(raw, snapshot, number, keys, values, depth, bounds, limits),
    else => Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not an index b-tree page"))
  }
}

pure unchanged_step(snapshot: page.Snapshot) -> DeleteStep {
  DeleteStep(snapshot: snapshot, removed: false, kind: Unchanged, has_split: false, split_right: 0, promoted: zero_payload())
}

pure content_step(snapshot: page.Snapshot) -> DeleteStep {
  DeleteStep(snapshot: snapshot, removed: true, kind: Content, has_split: false, split_right: 0, promoted: zero_payload())
}

pure gone_step(snapshot: page.Snapshot) -> DeleteStep {
  DeleteStep(snapshot: snapshot, removed: true, kind: Gone, has_split: false, split_right: 0, promoted: zero_payload())
}

pure split_step(snapshot: page.Snapshot, split_right: Int, promoted: Payload) -> DeleteStep {
  DeleteStep(snapshot: snapshot, removed: true, kind: Content, has_split: true, split_right: split_right, promoted: promoted)
}

proc delete_leaf_fast(raw: fast_page.RawPage, snapshot: page.Snapshot, number: Int, keys: List[ordering.KeyPart], values: List[value.Value], is_root: Bool, bounds: KeyBounds, limits: transaction.Limits) -> Result[DeleteStep, failure.DbError] {
  let n = raw.offsets.len()
  var lo = 0
  var hi = n
  while lo < hi {
    let mid = (lo + hi) / 2
    let record = leaf_record_at(snapshot, number, raw, mid, keys)?
    let order = compare_records(record, values, keys, number)?
    if order < 0 { lo = mid + 1 } else { hi = mid }
  }
  let position = lo
  var found = false
  var position_record: List[value.Value] = []
  if position < n {
    let record = leaf_record_at(snapshot, number, raw, position, keys)?
    position_record = record
    found = compare_records(record, values, keys, number)? == 0
  }
  var first_record: List[value.Value]? = null
  if bounds.has_lo and n > 0 {
    if position == 0 and position < n { first_record = position_record } else { first_record = leaf_record_at(snapshot, number, raw, 0, keys)? }
  }
  var last_record: List[value.Value]? = null
  if bounds.has_hi and n > 0 {
    if position == n - 1 and position < n { last_record = position_record } else { last_record = leaf_record_at(snapshot, number, raw, n - 1, keys)? }
  }
  var before_record: List[value.Value]? = null
  var after_record: List[value.Value]? = null
  if n > 1 {
    if position > 0 and position < n {
      before_record = leaf_record_at(snapshot, number, raw, position - 1, keys)?
      after_record = position_record
    } else if position >= n {
      before_record = leaf_record_at(snapshot, number, raw, n - 2, keys)?
      if n - 1 == position { after_record = position_record } else { after_record = leaf_record_at(snapshot, number, raw, n - 1, keys)? }
    } else {
      before_record = position_record
      after_record = leaf_record_at(snapshot, number, raw, 1, keys)?
    }
  }
  check_existing_local(number, keys, bounds, n, first_record, last_record, before_record, after_record)?
  if !found { return Ok(unchanged_step(snapshot)) }
  let old_cell = fast_page.index_leaf_cell(raw, position)?
  var current = snapshot
  if old_cell.overflow_page != null {
    current = free_overflow(current, old_cell.overflow_page ?? 0, limits)?
  }
  let prefix = fast_page.header_prefix(current, number)?
  let encoded_opt = fast_page.encode_index_leaf_removed(raw, number, snapshot.format.page_size, snapshot.format.usable_size, prefix, position)?
  if encoded_opt != null {
    let encoded = encoded_opt ?? b""
    let written = space.put_page(current, number, encoded, limits)?
    if n == 1 and !is_root { return Ok(gone_step(written)) }
    return Ok(content_step(written))
  }
  var remaining: List[pagecodec.IndexLeafCell] = []
  for i in range(n) {
    if i != position { remaining += [fast_page.index_leaf_cell(raw, i)?] }
  }
  let written = write_page(current, number, leaf_page_content(remaining), limits)?
  if remaining.len() == 0 and !is_root { return Ok(gone_step(written)) }
  Ok(content_step(written))
}

proc finish_fixed_parent(snapshot: page.Snapshot, number: Int, fix: ParentFix, limits: transaction.Limits) -> Result[DeleteStep, failure.DbError] {
  if fix.cells.len() == 0 {
    var none: List[pagecodec.IndexInteriorCell] = []
    let written = write_page(fix.snapshot, number, interior_page_content(none, fix.right), limits)?
    return Ok(gone_step(written))
  }
  let written = write_or_split_interior(fix.snapshot, number, fix.cells, fix.right, limits)?
  if !written.has_split {
    return Ok(content_step(written.snapshot))
  }
  Ok(split_step(written.snapshot, written.split_right, written.promoted))
}

proc raw_interior_cells(raw: fast_page.RawPage) -> Result[List[pagecodec.IndexInteriorCell], failure.DbError] {
  var out: List[pagecodec.IndexInteriorCell] = []
  let n = raw.offsets.len()
  var i = 0
  while i < n {
    out += [fast_page.index_interior_cell(raw, i)?]
    i += 1
  }
  Ok(out)
}

proc raw_interior_records(snapshot: page.Snapshot, number: Int, raw: fast_page.RawPage, keys: List[ordering.KeyPart]) -> Result[List[List[value.Value]], failure.DbError] {
  var records: List[List[value.Value]] = []
  let n = raw.offsets.len()
  var i = 0
  while i < n {
    records += [interior_record_at(snapshot, number, raw, i, keys)?]
    i += 1
  }
  Ok(records)
}

proc delete_interior(raw: fast_page.RawPage, snapshot: page.Snapshot, number: Int, keys: List[ordering.KeyPart], values: List[value.Value], depth: Int, bounds: KeyBounds, limits: transaction.Limits) -> Result[DeleteStep, failure.DbError] {
  let n = raw.offsets.len()
  let right = raw.right_child ?? 0
  if right <= 0 {
    return Err(failure.DbError.Corrupt(page: number, message: "interior index page has no right child"))
  }
  var lo = 0
  var hi = n
  while lo < hi {
    let mid = (lo + hi) / 2
    let record = interior_record_at(snapshot, number, raw, mid, keys)?
    let order = compare_records(record, values, keys, number)?
    if order < 0 { lo = mid + 1 } else { hi = mid }
  }
  let j = lo
  var equal = false
  var position_record: List[value.Value] = []
  if j < n {
    let found = interior_record_at(snapshot, number, raw, j, keys)?
    position_record = found
    equal = compare_records(found, values, keys, number)? == 0
  }
  var first_record: List[value.Value]? = null
  var last_record: List[value.Value]? = null
  if n > 0 {
    if bounds.has_lo {
      if j == 0 and j < n { first_record = position_record } else { first_record = interior_record_at(snapshot, number, raw, 0, keys)? }
    }
    if bounds.has_hi {
      if j == n - 1 and j < n { last_record = position_record } else { last_record = interior_record_at(snapshot, number, raw, n - 1, keys)? }
    }
  }
  var before_record: List[value.Value]? = null
  var after_record: List[value.Value]? = null
  if n > 1 {
    if j > 0 and j < n {
      before_record = interior_record_at(snapshot, number, raw, j - 1, keys)?
      after_record = position_record
    } else if j >= n {
      before_record = interior_record_at(snapshot, number, raw, n - 2, keys)?
      after_record = interior_record_at(snapshot, number, raw, n - 1, keys)?
    } else {
      before_record = position_record
      after_record = interior_record_at(snapshot, number, raw, 1, keys)?
    }
  }
  check_existing_local(number, keys, bounds, n, first_record, last_record, before_record, after_record)?
  if equal {
    let cells = raw_interior_cells(raw)?
    let records = raw_interior_records(snapshot, number, raw, keys)?
    return delete_interior_entry(snapshot, number, keys, cells, records, right, bounds, j, depth, limits)
  }
  var child = right
  if j < n {
    child = (fast_page.index_interior_cell(raw, j)?).left_child
  }
  var child_bounds = bounds
  if j > 0 {
    var lower = position_record
    if j >= n {
      lower = interior_record_at(snapshot, number, raw, j - 1, keys)?
    } else if before_record != null {
      lower = before_record ?? position_record
    } else {
      lower = interior_record_at(snapshot, number, raw, j - 1, keys)?
    }
    child_bounds = KeyBounds(has_lo: true, lo: lower, has_hi: child_bounds.has_hi, hi: child_bounds.hi)
  }
  if j < n {
    child_bounds = KeyBounds(has_lo: child_bounds.has_lo, lo: child_bounds.lo, has_hi: true, hi: position_record)
  }
  let step = delete_from(snapshot, child, keys, values, false, depth + 1, child_bounds, limits)?
  match step.kind {
    Unchanged => Ok(unchanged_step(step.snapshot))
    Gone => {
      if n == 0 {
        let freed = space.free(step.snapshot, child, limits)?
        let written = write_page(freed, number, leaf_page_content([]), limits)?
        return Ok(gone_step(written))
      }
      let cells = raw_interior_cells(raw)?
      let records = raw_interior_records(snapshot, number, raw, keys)?
      let fix = fix_empty_child(step.snapshot, number, keys, cells, records, right, bounds, j, limits)?
      finish_fixed_parent(fix.snapshot, number, fix, limits)
    }
    Content => {
      if !step.has_split {
        return Ok(content_step(step.snapshot))
      }
      let cells = raw_interior_cells(raw)?
      var updated: List[pagecodec.IndexInteriorCell] = []
      var new_right = right
      if j < n {
        for i in range(n) {
          if i == j {
            updated += [to_interior_cell(child, step.promoted)]
            updated += [to_interior_cell(step.split_right, interior_payload(cells[j]))]
          } else {
            updated += [cells[i]]
          }
        }
      } else {
        for i in range(n) {
          updated += [cells[i]]
        }
        updated += [to_interior_cell(child, step.promoted)]
        new_right = step.split_right
      }
      let written = write_or_split_interior(step.snapshot, number, updated, new_right, limits)?
      if !written.has_split {
        return Ok(content_step(written.snapshot))
      }
      Ok(split_step(written.snapshot, written.split_right, written.promoted))
    }
  }
}

proc delete_interior_entry(snapshot: page.Snapshot, number: Int, keys: List[ordering.KeyPart], cells: List[pagecodec.IndexInteriorCell], records: List[List[value.Value]], right: Int, bounds: KeyBounds, j: Int, depth: Int, limits: transaction.Limits) -> Result[DeleteStep, failure.DbError] {
  let old = cells[j]
  let child = old.left_child
  var child_bounds = KeyBounds(has_lo: bounds.has_lo, lo: bounds.lo, has_hi: true, hi: records[j])
  if j > 0 {
    child_bounds = KeyBounds(has_lo: true, lo: records[j - 1], has_hi: true, hi: records[j])
  }
  let extracted = extract_max(snapshot, child, keys, child_bounds, depth + 1, limits)?
  match extracted.kind {
    Unchanged => Err(failure.DbError.Corrupt(page: number, message: "index left subtree has no predecessor entry"))
    Content => {
      var current = extracted.snapshot
      if old.overflow_page != null {
        current = free_overflow(current, old.overflow_page ?? 0, limits)?
      }
      if extracted.has_split {
        var updated: List[pagecodec.IndexInteriorCell] = []
        for i in range(cells.len()) {
          if i == j {
            updated += [to_interior_cell(child, extracted.promoted)]
            updated += [to_interior_cell(extracted.split_right, extracted.payload)]
          } else {
            updated += [cells[i]]
          }
        }
        let written = write_or_split_interior(current, number, updated, right, limits)?
        if !written.has_split {
          return Ok(content_step(written.snapshot))
        }
        return Ok(split_step(written.snapshot, written.split_right, written.promoted))
      }
      let updated = replace_cell_payload(cells, j, child, extracted.payload)
      let written = write_or_split_interior(current, number, updated, right, limits)?
      if !written.has_split {
        return Ok(content_step(written.snapshot))
      }
      Ok(split_step(written.snapshot, written.split_right, written.promoted))
    }
    Gone => {
      var current = extracted.snapshot
      if old.overflow_page != null {
        current = free_overflow(current, old.overflow_page ?? 0, limits)?
      }
      let updated = replace_cell_payload(cells, j, child, extracted.payload)
      let updated_records = replace_record(records, j, extracted.values)
      let fix = fix_empty_child(current, number, keys, updated, updated_records, right, bounds, j, limits)?
      finish_fixed_parent(fix.snapshot, number, fix, limits)
    }
  }
}

proc extract_max(snapshot: page.Snapshot, number: Int, keys: List[ordering.KeyPart], bounds: KeyBounds, depth: Int, limits: transaction.Limits) -> Result[Extracted, failure.DbError] {
  if depth > tree.max_depth() {
    return Err(failure.DbError.Corrupt(page: number, message: f"index tree depth exceeds {tree.max_depth()}"))
  }
  let decoded = read_decoded(snapshot, number)?
  match decoded.kind {
    pagecodec.LeafIndex => {
      let cells = leaf_cells_of(decoded.cells, number)?
      if cells.len() == 0 {
        return Err(failure.DbError.Corrupt(page: number, message: "index leaf page has no entry to remove"))
      }
      let records = leaf_records(snapshot, number, cells, keys, bounds)?
      let last = cells.len() - 1
      let removed_payload = leaf_payload(cells[last])
      let removed_values = records[last]
      var remaining: List[pagecodec.IndexLeafCell] = []
      for i in range(last) {
        remaining += [cells[i]]
      }
      let written = write_page(snapshot, number, leaf_page_content(remaining), limits)?
      if last == 0 {
        return Ok(Extracted(snapshot: written, payload: removed_payload, values: removed_values, kind: Gone, has_split: false, split_right: 0, promoted: zero_payload()))
      }
      Ok(Extracted(snapshot: written, payload: removed_payload, values: removed_values, kind: Content, has_split: false, split_right: 0, promoted: zero_payload()))
    }
    pagecodec.InteriorIndex => {
      let cells = interior_cells_of(decoded.cells, number)?
      let n = cells.len()
      let right = decoded.right_child ?? 0
      if right <= 0 {
        return Err(failure.DbError.Corrupt(page: number, message: "interior index page has no right child"))
      }
      check_child(snapshot, number, right, f"index interior child page {right} is invalid")?
      let records = interior_records(snapshot, number, cells, keys, bounds)?
      let child_bounds = if n == 0 {
        bounds
      } else {
        KeyBounds(has_lo: true, lo: records[n - 1], has_hi: bounds.has_hi, hi: bounds.hi)
      }
      let step = extract_max(snapshot, right, keys, child_bounds, depth + 1, limits)?
      match step.kind {
        Unchanged => Err(failure.DbError.Corrupt(page: number, message: "index subtree has no maximum entry"))
        Gone => {
          if n == 0 {
            let freed = space.free(step.snapshot, right, limits)?
            let written = write_page(freed, number, leaf_page_content([]), limits)?
            return Ok(Extracted(snapshot: written, payload: step.payload, values: step.values, kind: Gone, has_split: false, split_right: 0, promoted: zero_payload()))
          }
          let fix = fix_empty_child(step.snapshot, number, keys, cells, records, right, bounds, n, limits)?
          if fix.cells.len() == 0 {
            var none: List[pagecodec.IndexInteriorCell] = []
            let written = write_page(fix.snapshot, number, interior_page_content(none, fix.right), limits)?
            return Ok(Extracted(snapshot: written, payload: step.payload, values: step.values, kind: Gone, has_split: false, split_right: 0, promoted: zero_payload()))
          }
          let written = write_or_split_interior(fix.snapshot, number, fix.cells, fix.right, limits)?
          if !written.has_split {
            return Ok(Extracted(snapshot: written.snapshot, payload: step.payload, values: step.values, kind: Content, has_split: false, split_right: 0, promoted: zero_payload()))
          }
          Ok(Extracted(snapshot: written.snapshot, payload: step.payload, values: step.values, kind: Content, has_split: true, split_right: written.split_right, promoted: written.promoted))
        }
        Content => {
          if !step.has_split {
            return Ok(Extracted(snapshot: step.snapshot, payload: step.payload, values: step.values, kind: Content, has_split: false, split_right: 0, promoted: zero_payload()))
          }
          var updated: List[pagecodec.IndexInteriorCell] = []
          for i in range(n) {
            updated += [cells[i]]
          }
          updated += [to_interior_cell(right, step.promoted)]
          let written = write_or_split_interior(step.snapshot, number, updated, step.split_right, limits)?
          if !written.has_split {
            return Ok(Extracted(snapshot: written.snapshot, payload: step.payload, values: step.values, kind: Content, has_split: false, split_right: 0, promoted: zero_payload()))
          }
          Ok(Extracted(snapshot: written.snapshot, payload: step.payload, values: step.values, kind: Content, has_split: true, split_right: written.split_right, promoted: written.promoted))
        }
      }
    }
    else => Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not an index b-tree page"))
  }
}

pure replace_cell_payload(cells: List[pagecodec.IndexInteriorCell], j: Int, left_child: Int, payload: Payload) -> List[pagecodec.IndexInteriorCell] {
  var updated: List[pagecodec.IndexInteriorCell] = []
  for i in range(cells.len()) {
    if i == j {
      updated += [to_interior_cell(left_child, payload)]
    } else {
      updated += [cells[i]]
    }
  }
  updated
}

pure replace_record(records: List[List[value.Value]], j: Int, values: List[value.Value]) -> List[List[value.Value]] {
  var updated: List[List[value.Value]] = []
  for i in range(records.len()) {
    if i == j {
      updated += [values]
    } else {
      updated += [records[i]]
    }
  }
  updated
}

pure drop_parent_cell(cells: List[pagecodec.IndexInteriorCell], index: Int) -> List[pagecodec.IndexInteriorCell] {
  var out: List[pagecodec.IndexInteriorCell] = []
  for i in range(cells.len()) {
    if i != index {
      out += [cells[i]]
    }
  }
  out
}

pure target_page_of(cells: List[pagecodec.IndexInteriorCell], right: Int, c: Int) -> Int {
  if c < cells.len() { cells[c].left_child } else { right }
}

pure choose_split(sizes: List[Int], left_offset: Int, right_offset: Int, header_size: Int, usable: Int) -> Int {
  let len = sizes.len()
  if len < 3 { return -1 }
  var total = 0
  for size in sizes {
    total += size
  }
  var best = -1
  var best_diff = 0
  var prefix = 0
  for s in range(1, len - 1) {
    prefix += sizes[s - 1]
    let left_bytes = left_offset + header_size + s * 2 + prefix
    let right_bytes = right_offset + header_size + (len - 1 - s) * 2 + (total - prefix - sizes[s])
    if left_bytes <= usable and right_bytes <= usable {
      var diff = left_bytes - right_bytes
      if diff < 0 { diff = -diff }
      if best == -1 or diff < best_diff {
        best = s
        best_diff = diff
      }
    }
  }
  best
}

proc fix_empty_child(snapshot: page.Snapshot, number: Int, keys: List[ordering.KeyPart], cells: List[pagecodec.IndexInteriorCell], records: List[List[value.Value]], right: Int, bounds: KeyBounds, c: Int, limits: transaction.Limits) -> Result[ParentFix, failure.DbError] {
  let n = cells.len()
  if c < 0 or c > n {
    return Err(failure.DbError.Corrupt(page: number, message: f"empty index child index {c} is outside 0..{n}"))
  }
  let empty_page = target_page_of(cells, right, c)
  check_child(snapshot, number, empty_page, f"empty index child page {empty_page} is invalid")?
  let empty_decoded = read_decoded(snapshot, empty_page)?
  let is_leaf = match empty_decoded.kind {
    pagecodec.LeafIndex => true
    pagecodec.InteriorIndex => false
    else => { return Err(failure.DbError.Corrupt(page: empty_page, message: f"page {empty_page} is not an index b-tree page")) }
  }
  if empty_decoded.cells.len() != 0 {
    return Err(failure.DbError.Corrupt(page: empty_page, message: "index child page to rebalance still has entries"))
  }
  var sep_index = 0
  var sibling_page = 0
  var left_sibling = false
  if c > 0 {
    sep_index = c - 1
    left_sibling = true
    sibling_page = cells[sep_index].left_child
  } else {
    sep_index = 0
    left_sibling = false
    sibling_page = if n > 1 { cells[1].left_child } else { right }
  }
  check_child(snapshot, number, sibling_page, f"index sibling page {sibling_page} is invalid")?
  if sibling_page == empty_page {
    return Err(failure.DbError.Corrupt(page: number, message: "index sibling points to the empty child page"))
  }
  let sibling_decoded = read_decoded(snapshot, sibling_page)?
  let same_kind = if is_leaf {
    match sibling_decoded.kind {
      pagecodec.LeafIndex => true
      else => false
    }
  } else {
    match sibling_decoded.kind {
      pagecodec.InteriorIndex => true
      else => false
    }
  }
  if !same_kind {
    return Err(failure.DbError.Corrupt(page: sibling_page, message: "index sibling pages differ in page kind"))
  }
  var s_bounds = bounds
  if c > 0 {
    if sep_index > 0 {
      s_bounds = KeyBounds(has_lo: true, lo: records[sep_index - 1], has_hi: true, hi: records[sep_index])
    } else {
      s_bounds = KeyBounds(has_lo: bounds.has_lo, lo: bounds.lo, has_hi: true, hi: records[sep_index])
    }
  } else {
    if n > 1 {
      s_bounds = KeyBounds(has_lo: true, lo: records[0], has_hi: true, hi: records[1])
    } else {
      s_bounds = KeyBounds(has_lo: true, lo: records[0], has_hi: bounds.has_hi, hi: bounds.hi)
    }
  }
  let left_page = if left_sibling { sibling_page } else { empty_page }
  let right_page = if left_sibling { empty_page } else { sibling_page }
  if is_leaf {
    fix_leaf_pair(snapshot, keys, cells, right, sep_index, left_sibling, left_page, right_page, sibling_decoded, sibling_page, s_bounds, limits)
  } else {
    fix_interior_pair(snapshot, keys, cells, right, sep_index, left_sibling, left_page, right_page, sibling_decoded, sibling_page, empty_decoded, empty_page, s_bounds, limits)
  }
}

proc fix_leaf_pair(snapshot: page.Snapshot, keys: List[ordering.KeyPart], cells: List[pagecodec.IndexInteriorCell], right: Int, sep_index: Int, left_sibling: Bool, left_page: Int, right_page: Int, sibling_decoded: pagecodec.BTreePage, sibling_page: Int, s_bounds: KeyBounds, limits: transaction.Limits) -> Result[ParentFix, failure.DbError] {
  let usable = snapshot.format.usable_size
  let s_cells = leaf_cells_of(sibling_decoded.cells, sibling_page)?
  if s_cells.len() == 0 {
    return Err(failure.DbError.Corrupt(page: sibling_page, message: "index sibling page has no entries"))
  }
  let _ = leaf_records(snapshot, sibling_page, s_cells, keys, s_bounds)?
  let sep = cells[sep_index]
  var entries: List[Payload] = []
  if left_sibling {
    for cell in s_cells {
      entries += [leaf_payload(cell)]
    }
    entries += [interior_payload(sep)]
  } else {
    entries += [interior_payload(sep)]
    for cell in s_cells {
      entries += [leaf_payload(cell)]
    }
  }
  let len = entries.len()
  if len == 2 {
    var merged: List[pagecodec.IndexLeafCell] = []
    for payload in entries {
      merged += [to_leaf_cell(payload)]
    }
    let written = write_page(snapshot, right_page, leaf_page_content(merged), limits)?
    let freed = space.free(written, left_page, limits)?
    let updated = drop_parent_cell(cells, sep_index)
    return Ok(ParentFix(snapshot: freed, cells: updated, right: right))
  }
  var sizes: List[Int] = []
  for payload in entries {
    sizes += [leaf_cell_size(to_leaf_cell(payload))]
  }
  let best = choose_split(sizes, pagecodec.header_offset(left_page), pagecodec.header_offset(right_page), 8, usable)
  if best < 0 {
    return Err(failure.DbError.TooBig(message: "index leaf rebalance cannot split entries across two pages"))
  }
  var left_cells: List[pagecodec.IndexLeafCell] = []
  for i in range(best) {
    left_cells += [to_leaf_cell(entries[i])]
  }
  var right_cells: List[pagecodec.IndexLeafCell] = []
  for i in range(best + 1, len) {
    right_cells += [to_leaf_cell(entries[i])]
  }
  let written_l = write_page(snapshot, left_page, leaf_page_content(left_cells), limits)?
  let written_r = write_page(written_l, right_page, leaf_page_content(right_cells), limits)?
  var updated: List[pagecodec.IndexInteriorCell] = []
  for i in range(cells.len()) {
    if i == sep_index {
      updated += [to_interior_cell(left_page, entries[best])]
    } else {
      updated += [cells[i]]
    }
  }
  Ok(ParentFix(snapshot: written_r, cells: updated, right: right))
}

proc fix_interior_pair(snapshot: page.Snapshot, keys: List[ordering.KeyPart], cells: List[pagecodec.IndexInteriorCell], right: Int, sep_index: Int, left_sibling: Bool, left_page: Int, right_page: Int, sibling_decoded: pagecodec.BTreePage, sibling_page: Int, empty_decoded: pagecodec.BTreePage, empty_page: Int, s_bounds: KeyBounds, limits: transaction.Limits) -> Result[ParentFix, failure.DbError] {
  let usable = snapshot.format.usable_size
  let s_cells = interior_cells_of(sibling_decoded.cells, sibling_page)?
  if s_cells.len() == 0 {
    return Err(failure.DbError.Corrupt(page: sibling_page, message: "index sibling page has no entries"))
  }
  let s_right = sibling_decoded.right_child ?? 0
  if s_right <= 0 {
    return Err(failure.DbError.Corrupt(page: sibling_page, message: "interior index sibling has no right child"))
  }
  check_child(snapshot, sibling_page, s_right, f"interior index sibling child page {s_right} is invalid")?
  let _ = interior_records(snapshot, sibling_page, s_cells, keys, s_bounds)?
  let e_right = empty_decoded.right_child ?? 0
  if e_right <= 0 {
    return Err(failure.DbError.Corrupt(page: empty_page, message: "empty interior index page has no right child"))
  }
  check_child(snapshot, empty_page, e_right, f"empty interior index child page {e_right} is invalid")?
  let sep = cells[sep_index]
  var entries: List[StreamEntry] = []
  if left_sibling {
    for cell in s_cells {
      entries += [StreamEntry(payload: interior_payload(cell), left_child: cell.left_child)]
    }
    entries += [StreamEntry(payload: interior_payload(sep), left_child: s_right)]
  } else {
    entries += [StreamEntry(payload: interior_payload(sep), left_child: e_right)]
    for cell in s_cells {
      entries += [StreamEntry(payload: interior_payload(cell), left_child: cell.left_child)]
    }
  }
  let rightmost = if left_sibling { e_right } else { s_right }
  let len = entries.len()
  if len == 2 {
    var merged: List[pagecodec.IndexInteriorCell] = []
    for entry in entries {
      merged += [to_interior_cell(entry.left_child, entry.payload)]
    }
    let written = write_page(snapshot, right_page, interior_page_content(merged, rightmost), limits)?
    let freed = space.free(written, left_page, limits)?
    let updated = drop_parent_cell(cells, sep_index)
    return Ok(ParentFix(snapshot: freed, cells: updated, right: right))
  }
  var sizes: List[Int] = []
  for entry in entries {
    sizes += [interior_cell_size(to_interior_cell(entry.left_child, entry.payload))]
  }
  let best = choose_split(sizes, pagecodec.header_offset(left_page), pagecodec.header_offset(right_page), 12, usable)
  if best < 0 {
    return Err(failure.DbError.TooBig(message: "interior index rebalance cannot split entries across two pages"))
  }
  var left_cells: List[pagecodec.IndexInteriorCell] = []
  for i in range(best) {
    left_cells += [to_interior_cell(entries[i].left_child, entries[i].payload)]
  }
  var right_cells: List[pagecodec.IndexInteriorCell] = []
  for i in range(best + 1, len) {
    right_cells += [to_interior_cell(entries[i].left_child, entries[i].payload)]
  }
  let written_l = write_page(snapshot, left_page, interior_page_content(left_cells, entries[best].left_child), limits)?
  let written_r = write_page(written_l, right_page, interior_page_content(right_cells, rightmost), limits)?
  var updated: List[pagecodec.IndexInteriorCell] = []
  for i in range(cells.len()) {
    if i == sep_index {
      updated += [to_interior_cell(left_page, entries[best].payload)]
    } else {
      updated += [cells[i]]
    }
  }
  Ok(ParentFix(snapshot: written_r, cells: updated, right: right))
}

proc collect_tree_pages(snapshot: page.Snapshot, root: Int) -> Result[List[Int], failure.DbError] {
  let usable = snapshot.format.usable_size
  var pages: List[Int] = []
  var seen: Map[Bool] = {}
  var stack: List[Int] = [root]
  while stack.len() > 0 {
    let number = stack[stack.len() - 1]
    stack = stack[..stack.len() - 1]
    let key = f"{number}"
    if seen.get(key) is Ok(_) {
      return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is reached more than once"))
    }
    seen[key] = true
    pages += [number]
    let decoded = read_decoded(snapshot, number)?
    match decoded.kind {
      pagecodec.LeafIndex => {
        let cells = leaf_cells_of(decoded.cells, number)?
        for cell in cells {
          if cell.overflow_page != null {
            var next = cell.overflow_page ?? 0
            while next != 0 {
              if next < 2 or next > snapshot.page_count {
                return Err(failure.DbError.Corrupt(page: next, message: f"overflow page {next} is outside 2..{snapshot.page_count}"))
              }
              let over_key = f"{next}"
              if seen.get(over_key) is Ok(_) {
                return Err(failure.DbError.Corrupt(page: next, message: f"page {next} is reached more than once"))
              }
              seen[over_key] = true
              pages += [next]
              let image = source.read_page(snapshot, next)?
              let over = pagecodec.decode_overflow_page(image, next, usable)?
              next = over.next_page
            }
          }
        }
      }
      pagecodec.InteriorIndex => {
        let cells = interior_cells_of(decoded.cells, number)?
        for cell in cells {
          if cell.overflow_page != null {
            var next = cell.overflow_page ?? 0
            while next != 0 {
              if next < 2 or next > snapshot.page_count {
                return Err(failure.DbError.Corrupt(page: next, message: f"overflow page {next} is outside 2..{snapshot.page_count}"))
              }
              let over_key = f"{next}"
              if seen.get(over_key) is Ok(_) {
                return Err(failure.DbError.Corrupt(page: next, message: f"page {next} is reached more than once"))
              }
              seen[over_key] = true
              pages += [next]
              let image = source.read_page(snapshot, next)?
              let over = pagecodec.decode_overflow_page(image, next, usable)?
              next = over.next_page
            }
          }
          stack += [cell.left_child]
        }
        let right = decoded.right_child ?? 0
        if right <= 0 {
          return Err(failure.DbError.Corrupt(page: number, message: "interior index page has no right child"))
        }
        stack += [right]
      }
      else => return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not an index b-tree page"))
    }
  }
  Ok(pages)
}
