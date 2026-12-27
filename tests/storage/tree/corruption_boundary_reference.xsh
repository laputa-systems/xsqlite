##! Corruption-boundary reference tests. They drive the real lazy B-tree entry points against
##! file-backed external snapshots whose pages carry header, cell-pointer, cell, freeblock and
##! off-search-path corruptions, and require every entry point to agree with the full validated
##! decode path (identical acceptance or identical Corrupt page and message). They also check the
##! internal overlay trust path, byte-identical writes for intact pages and a SQLite comparison.

use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.value
use src.storage.codec.ordering
use src.storage.codec.page as page
use src.storage.codec.record
use src.storage.tree.fast_page
use src.storage.tree.index
use src.storage.tree.index_write
use src.storage.tree.payload
use src.storage.tree.record_fast
use src.storage.tree.source
use src.storage.tree.table
use src.storage.tree.table_write
use src.storage.tree.types as tree
use src.storage.space
use sqlite

type CorruptCase = {name: Str, page: Int, pages: List[Bytes]}

type KeyBound = {has_lo: Bool, lo: List[value.Value], has_hi: Bool, hi: List[value.Value]}
type IntBound = {has_lo: Bool, lo: Int, has_hi: Bool, hi: Int}
type RefIndexPage = {kind: page.PageKind, records: List[List[value.Value]]}
type RefSeekFrame = {page_number: Int, has_candidate: Bool, candidate: List[value.Value]}

pure error_class(message: Str) -> Str {
  if message.starts_with("unknown b-tree page type") { return "page-kind" }
  if message.ends_with("is not an index b-tree page") or message.ends_with("is not a table b-tree page") { return "page-kind" }
  if message.starts_with("cell pointer array count") { return "pointer-array" }
  if message.starts_with("cell ") and message.ends_with("is outside the cell content area") { return "pointer-offset" }
  if message.starts_with("cell content offset") or message.starts_with("fragmented byte") or message.starts_with("fragments exceed") or message.starts_with("b-tree header") or message.starts_with("invalid page") or message.starts_with("invalid usable") { return "header" }
  if message.starts_with("freeblock") or message == "cells or freeblocks overlap" or message == "cell or freeblock lies outside the cell content area" or message.starts_with("page regions exceed") { return "freeblock-region" }
  if message.starts_with("varint") or message.starts_with("truncated varint") or message.starts_with("negative payload") or message.ends_with("payload exceeds the page") or message.ends_with("overflow link exceeds the page") or message.ends_with("page number is zero") or message.ends_with("page number exceeds 32 bits") or message.ends_with("points to the page itself") or message.ends_with("is the lock-byte page") or message.starts_with("overflow ") { return "cell-payload" }
  if message.starts_with("truncated record") or message.starts_with("invalid record") or message.starts_with("reserved serial") or message.starts_with("negative serial") or message.starts_with("record ") or message.starts_with("record body") { return "record" }
  if message.starts_with("index keys") or message.starts_with("index record") or message.starts_with("index records") or message.starts_with("table leaf") or message.starts_with("table interior") or message.starts_with("rowid ") or message.starts_with("interior key ") or message.starts_with("empty index leaf") { return "order-bounds" }
  if message.starts_with("index tree") or message.starts_with("table tree") or message.starts_with("index page visits") or message.starts_with("page ") or message.starts_with("interior ") or message.starts_with("expected a table") or message.starts_with("non-index") or message.starts_with("non-interior") { return "tree" }
  message
}

pure error_signature(error: Error) -> Str {
  match error {
    failure.DbError.Corrupt {page, message} => f"corrupt:{page}:{error_class(message)}:{message}",
    failure.DbError.Unsupported {feature, message} => f"unsupported:{feature}:{message}",
    failure.DbError.Mismatch {message} => f"mismatch:{error_class(message)}:{message}",
    failure.DbError.TooBig {message} => f"toobig:{error_class(message)}",
    failure.DbError.Range {message} => f"range:{message}",
    failure.DbError.Misuse {message} => f"misuse:{message}",
    failure.DbError.Io {operation, message} => f"io:{operation}:{message}",
    else => "other",
  }
}

pure with_page(pages: List[Bytes], number: Int, image: Bytes) -> List[Bytes] {
  var out: List[Bytes] = []
  var index = 0
  while index < pages.len() {
    if index == number - 1 { out += [image] } else { out += [pages[index]] }
    index += 1
  }
  out
}

proc page_one(page_count: Int) -> Result[Bytes] {
  let base = space.new_database(512)?
  let image = match base.overlay.get("1") {
    Ok(data) => data,
    Err(_) => bytes.zero(512)?,
  }
  Ok(replace_bytes(image, 28, [(page_count / 16777216) % 256, (page_count / 65536) % 256, (page_count / 256) % 256, page_count % 256]))
}

pure replace_bytes(data: Bytes, offset: Int, replacement: List[Int]) -> Bytes {
  var octets: List[Int] = []
  var i = 0
  while i < data.len() {
    let slot = i - offset
    if slot >= 0 and slot < replacement.len() {
      octets += [replacement[slot]]
    } else {
      octets += [data.byte_at(i) ?? 0]
    }
    i += 1
  }
  match bytes.from_ints(octets) {
    Ok(out) => out,
    Err(_) => data,
  }
}

pure patch_bytes(data: Bytes, offset: Int, value: Int) -> Bytes {
  replace_bytes(data, offset, [value])
}

pure patch_u32(data: Bytes, offset: Int, value: Int) -> Bytes {
  replace_bytes(data, offset, [value.word_shr(24).word_and(255), value.word_shr(16).word_and(255), value.word_shr(8).word_and(255), value.word_and(255)])
}

pure header_size_of(image: Bytes) -> Int {
  let kind = image.byte_at(0) ?? 0
  if kind == 2 or kind == 5 { 12 } else { 8 }
}

pure pointer_offset(image: Bytes, cell_index: Int) -> Int {
  let at = header_size_of(image) + cell_index * 2
  (image.byte_at(at) ?? 0) * 256 + (image.byte_at(at + 1) ?? 0)
}

pure index_record(key: Int) -> List[value.Value] {
  [value.SqlInt(key), value.SqlInt(key * 10)]
}

pure table_record(rowid: Int) -> List[value.Value] {
  [value.SqlInt(rowid), value.SqlText(bytes.from_text(f"row{rowid}"))]
}

proc index_leaf_image(page_number: Int, keys: List[Int]) -> Result[Bytes] {
  var cells: List[page.Cell] = []
  for key in keys {
    let encoded = record.encode(index_record(key))?
    cells += [page.IndexLeaf(page.IndexLeafCell(payload_size: encoded.len(), local_payload: encoded, overflow_page: null))]
  }
  page.encode(page.PageContent(kind: page.LeafIndex, cells: cells, right_child: null), page_number, 512, 512, null)
}

proc index_interior_image(page_number: Int, keys: List[Int], children: List[Int], right: Int) -> Result[Bytes] {
  var cells: List[page.Cell] = []
  var i = 0
  while i < keys.len() {
    let encoded = record.encode(index_record(keys[i]))?
    cells += [page.IndexInterior(page.IndexInteriorCell(left_child: children[i], payload_size: encoded.len(), local_payload: encoded, overflow_page: null))]
    i += 1
  }
  page.encode(page.PageContent(kind: page.InteriorIndex, cells: cells, right_child: right), page_number, 512, 512, null)
}

proc table_leaf_image(page_number: Int, rowids: List[Int]) -> Result[Bytes] {
  var cells: List[page.Cell] = []
  for rowid in rowids {
    let encoded = record.encode(table_record(rowid))?
    cells += [page.TableLeaf(page.TableLeafCell(rowid: rowid, payload_size: encoded.len(), local_payload: encoded, overflow_page: null))]
  }
  page.encode(page.PageContent(kind: page.LeafTable, cells: cells, right_child: null), page_number, 512, 512, null)
}

proc table_interior_image(page_number: Int, keys: List[Int], children: List[Int], right: Int) -> Result[Bytes] {
  var cells: List[page.Cell] = []
  var i = 0
  while i < keys.len() {
    cells += [page.TableInterior(page.TableInteriorCell(left_child: children[i], key: keys[i]))]
    i += 1
  }
  page.encode(page.PageContent(kind: page.InteriorTable, cells: cells, right_child: right), page_number, 512, 512, null)
}

proc index_base_pages() -> Result[List[Bytes]] {
  var pages: List[Bytes] = []
  pages += [page_one(4)?]
  pages += [index_interior_image(2, [5], [3], 4)?]
  pages += [index_leaf_image(3, [1, 3])?]
  pages += [index_leaf_image(4, [6, 7])?]
  Ok(pages)
}

proc table_base_pages() -> Result[List[Bytes]] {
  var pages: List[Bytes] = []
  pages += [page_one(4)?]
  pages += [table_interior_image(2, [5], [3], 4)?]
  pages += [table_leaf_image(3, [1, 5])?]
  pages += [table_leaf_image(4, [6, 7])?]
  Ok(pages)
}

proc overflow_index_pages() -> Result[List[Bytes]] {
  let long_text = "x".repeat(500)?
  let encoded = record.encode([value.SqlInt(1), value.SqlText(bytes.from_text(long_text))])?
  let local_len = page.index_local_length(512, encoded.len())?
  let local = encoded[..local_len]
  let overflow_image = page.encode_overflow_page(page.OverflowPage(next_page: 0, data: encoded[local_len..]), 3, 512, 512)?
  let cell: page.Cell = page.IndexLeaf(page.IndexLeafCell(payload_size: encoded.len(), local_payload: local, overflow_page: 3))
  let leaf = page.encode(page.PageContent(kind: page.LeafIndex, cells: [cell], right_child: null), 2, 512, 512, null)?
  var pages: List[Bytes] = []
  pages += [page_one(3)?]
  pages += [leaf]
  pages += [overflow_image]
  Ok(pages)
}

proc write_pages(path: Path, pages: List[Bytes]) -> Result[Unit] {
  path.write(bytes.concat(pages))?
  Ok(())
}

pure external_snapshot(path: Path, page_count: Int) -> cpage.Snapshot {
  cpage.Snapshot(
    path: path,
    base: cpage.Generation(change_counter: 1, page_count: page_count, wal_salt: null, wal_frame: 0),
    format: cpage.PageFormat(page_size: 512, usable_size: 512),
    page_count: page_count,
    overlay: {},
    frames: {},
    wal_path: null,
  )
}

pure internal_snapshot(pages: List[Bytes]) -> cpage.Snapshot {
  var overlay: Map[Bytes] = {}
  var index = 0
  while index < pages.len() {
    overlay[f"{index + 1}"] = pages[index]
    index += 1
  }
  cpage.Snapshot(
    path: null,
    base: cpage.Generation(change_counter: 1, page_count: pages.len(), wal_salt: null, wal_frame: 0),
    format: cpage.PageFormat(page_size: 512, usable_size: 512),
    page_count: pages.len(),
    overlay: overlay,
    frames: {},
    wal_path: null,
  )
}

proc write_case_snapshot(dir: Path, name: Str, pages: List[Bytes]) -> Result[cpage.Snapshot] {
  let path = dir / f"{name}.db"
  write_pages(path, pages)?
  Ok(external_snapshot(path, pages.len()))
}

proc index_corrupt_cases() -> Result[List[CorruptCase]] {
  let base = index_base_pages()?
  let leaf = base[2]
  let root = base[1]
  let leaf_off0 = pointer_offset(leaf, 0)
  let leaf_off1 = pointer_offset(leaf, 1)
  var cases: List[CorruptCase] = []
  cases += [CorruptCase(name: "idx_kind", page: 3, pages: with_page(base, 3, patch_bytes(leaf, 0, 99)))]
  cases += [CorruptCase(name: "idx_ncell", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 3, [0, 255])))]
  cases += [CorruptCase(name: "idx_content_offset", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 5, [0, 8])))]
  cases += [CorruptCase(name: "idx_fragments", page: 3, pages: with_page(base, 3, patch_bytes(leaf, 7, 255)))]
  cases += [CorruptCase(name: "idx_freeblock_out", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 1, [0, 20])))]
  cases += [CorruptCase(name: "idx_pointer_out", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 8, [0, 0])))]
  cases += [CorruptCase(name: "idx_pointer_overlap", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 10, [leaf.byte_at(8) ?? 0, leaf.byte_at(9) ?? 0])))]
  let swapped = replace_bytes(replace_bytes(leaf, 8, [leaf.byte_at(10) ?? 0, leaf.byte_at(11) ?? 0]), 10, [leaf.byte_at(8) ?? 0, leaf.byte_at(9) ?? 0])
  cases += [CorruptCase(name: "idx_pointer_unsorted", page: 3, pages: with_page(base, 3, swapped))]
  let truncated = replace_bytes(replace_bytes(leaf, 8, [1, 248]), 504, [128, 128, 128, 128, 128, 128, 128, 128])
  cases += [CorruptCase(name: "idx_varint_truncated", page: 3, pages: with_page(base, 3, truncated))]
  cases += [CorruptCase(name: "idx_payload_too_big", page: 3, pages: with_page(base, 3, replace_bytes(leaf, leaf_off0, [134, 141, 32])))]
  cases += [CorruptCase(name: "idx_record_far_side", page: 3, pages: with_page(base, 3, patch_bytes(leaf, leaf_off1 + 1, 10)))]
  let overlap_free = replace_bytes(replace_bytes(leaf, 1, [0, leaf_off0 + 2]), leaf_off0 + 2, [0, 0, 0, 8])
  cases += [CorruptCase(name: "idx_freeblock_overlap", page: 3, pages: with_page(base, 3, overlap_free))]
  cases += [CorruptCase(name: "idx_right_child_zero", page: 2, pages: with_page(base, 2, replace_bytes(root, 8, [0, 0, 0, 0])))]
  cases += [CorruptCase(name: "idx_right_child_self", page: 2, pages: with_page(base, 2, replace_bytes(root, 8, [0, 0, 0, 2])))]
  let root_off0 = pointer_offset(root, 0)
  cases += [CorruptCase(name: "idx_left_child_zero", page: 2, pages: with_page(base, 2, replace_bytes(root, root_off0, [0, 0, 0, 0])))]
  cases += [CorruptCase(name: "idx_left_child_out", page: 2, pages: with_page(base, 2, replace_bytes(root, root_off0, [0, 0, 0, 99])))]
  cases += [CorruptCase(name: "idx_later_leaf_kind", page: 4, pages: with_page(base, 4, patch_bytes(base[3], 0, 99)))]
  let later_leaf_off = pointer_offset(base[3], 1)
  cases += [CorruptCase(name: "idx_later_leaf_record", page: 4, pages: with_page(base, 4, patch_bytes(base[3], later_leaf_off + 1, 10)))]
  let overflow = overflow_index_pages()?
  let overflow_leaf = overflow[1]
  let overflow_off = pointer_offset(overflow_leaf, 0)
  let encoded_len = (record.encode([value.SqlInt(1), value.SqlText(bytes.from_text("x".repeat(500)?))])?).len()
  let local_len = page.index_local_length(512, encoded_len)?
  let varint_len = if encoded_len < 128 { 1 } else if encoded_len < 16384 { 2 } else { 3 }
  let link_at = overflow_off + varint_len + local_len
  cases += [CorruptCase(name: "idx_overflow_zero", page: 2, pages: with_page(overflow, 2, replace_bytes(overflow_leaf, link_at, [0, 0, 0, 0])))]
  cases += [CorruptCase(name: "idx_overflow_out", page: 2, pages: with_page(overflow, 2, replace_bytes(overflow_leaf, link_at, [0, 0, 3, 231])))]
  Ok(cases)
}

proc table_corrupt_cases() -> Result[List[CorruptCase]] {
  let base = table_base_pages()?
  let leaf = base[2]
  let root = base[1]
  let leaf_off0 = pointer_offset(leaf, 0)
  let leaf_off1 = pointer_offset(leaf, 1)
  var cases: List[CorruptCase] = []
  cases += [CorruptCase(name: "tbl_kind", page: 3, pages: with_page(base, 3, patch_bytes(leaf, 0, 99)))]
  cases += [CorruptCase(name: "tbl_ncell", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 3, [0, 255])))]
  cases += [CorruptCase(name: "tbl_content_offset", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 5, [0, 8])))]
  cases += [CorruptCase(name: "tbl_fragments", page: 3, pages: with_page(base, 3, patch_bytes(leaf, 7, 255)))]
  cases += [CorruptCase(name: "tbl_freeblock_out", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 1, [0, 20])))]
  cases += [CorruptCase(name: "tbl_pointer_out", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 8, [0, 0])))]
  cases += [CorruptCase(name: "tbl_pointer_overlap", page: 3, pages: with_page(base, 3, replace_bytes(leaf, 10, [leaf.byte_at(8) ?? 0, leaf.byte_at(9) ?? 0])))]
  let swapped = replace_bytes(replace_bytes(leaf, 8, [leaf.byte_at(10) ?? 0, leaf.byte_at(11) ?? 0]), 10, [leaf.byte_at(8) ?? 0, leaf.byte_at(9) ?? 0])
  cases += [CorruptCase(name: "tbl_pointer_unsorted", page: 3, pages: with_page(base, 3, swapped))]
  cases += [CorruptCase(name: "tbl_payload_too_big", page: 3, pages: with_page(base, 3, replace_bytes(leaf, leaf_off0, [134, 141, 32])))]
  let malformed_far = patch_bytes(leaf, leaf_off1 + 2, 10)
  cases += [CorruptCase(name: "tbl_record_far_side", page: 3, pages: with_page(base, 3, malformed_far))]
  let overlap_free = replace_bytes(replace_bytes(leaf, 1, [0, leaf_off0 + 2]), leaf_off0 + 2, [0, 0, 0, 8])
  cases += [CorruptCase(name: "tbl_freeblock_overlap", page: 3, pages: with_page(base, 3, overlap_free))]
  cases += [CorruptCase(name: "tbl_right_child_zero", page: 2, pages: with_page(base, 2, replace_bytes(root, 8, [0, 0, 0, 0])))]
  let root_off0 = pointer_offset(root, 0)
  cases += [CorruptCase(name: "tbl_left_child_zero", page: 2, pages: with_page(base, 2, replace_bytes(root, root_off0, [0, 0, 0, 0])))]
  cases += [CorruptCase(name: "tbl_left_child_out", page: 2, pages: with_page(base, 2, replace_bytes(root, root_off0, [0, 0, 0, 99])))]
  cases += [CorruptCase(name: "tbl_later_leaf_kind", page: 4, pages: with_page(base, 4, patch_bytes(base[3], 0, 99)))]
  let later_leaf_off = pointer_offset(base[3], 1)
  cases += [CorruptCase(name: "tbl_later_leaf_record", page: 4, pages: with_page(base, 4, patch_bytes(base[3], later_leaf_off + 2, 10)))]
  Ok(cases)
}

proc collect_index_seek_records(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], target: List[value.Value], max_payload: Int) -> Result[Int] {
  var count = 0
  for entry in index.seek_scan(snapshot, root, keys, target, max_payload) {
    let _ = entry.values
    count += 1
  }
  Ok(count)
}

proc collect_index_scan_count(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], max_payload: Int) -> Result[Int] {
  var count = 0
  for entry in index.scan(snapshot, root, keys, tree.Forward, max_payload) {
    let _ = entry.values
    count += 1
  }
  Ok(count)
}

proc collect_table_scan_count(snapshot: cpage.Snapshot, root: Int, max_payload: Int) -> Result[Int] {
  var count = 0
  for row in table.scan(snapshot, root, tree.Forward, null, max_payload) {
    let _ = row.rowid
    count += 1
  }
  Ok(count)
}

pure root_key_bound() -> KeyBound {
  KeyBound(has_lo: false, lo: [], has_hi: false, hi: [])
}

pure root_int_bound() -> IntBound {
  IntBound(has_lo: false, lo: 0, has_hi: false, hi: 0)
}

proc ref_record(full: Bytes, page_number: Int) -> Result[List[value.Value], failure.DbError] {
  match record_fast.decode(full) {
    Ok(values) => Ok(values),
    Err(failure.DbError.Corrupt {message, ..}) => Err(failure.DbError.Corrupt(page: page_number, message: message)),
    Err(other) => Err(other),
  }
}

proc ref_compare_full(left: List[value.Value], right: List[value.Value], keys: List[ordering.KeyPart], page_number: Int) -> Result[Int, failure.DbError] {
  if left.len() < keys.len() or right.len() < keys.len() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {left.len()} values, fewer than {keys.len()} key parts"))
  }
  match ordering.compare_index(left, right, keys, keys.len()) {
    Ok(order) => Ok(order),
    Err(_) => Err(failure.DbError.Corrupt(page: page_number, message: "index records do not match the key parts")),
  }
}

proc ref_compare_prefix(record: List[value.Value], target: List[value.Value], keys: List[ordering.KeyPart], page_number: Int) -> Result[Int, failure.DbError] {
  if target.len() > keys.len() {
    return Err(failure.DbError.Mismatch(message: f"key prefix length {target.len()} exceeds {keys.len()} key parts"))
  }
  if record.len() < keys.len() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {record.len()} values, fewer than {keys.len()} key parts"))
  }
  match ordering.compare_index(record, target, keys, target.len()) {
    Ok(order) => Ok(order),
    Err(_) => Err(failure.DbError.Corrupt(page: page_number, message: "index record does not match the key prefix")),
  }
}

proc ref_validate_sequence(records: List[List[value.Value]], keys: List[ordering.KeyPart], bounds: KeyBound, page_number: Int) -> Result[Unit, failure.DbError] {
  for i in range(records.len()) {
    if records[i].len() < keys.len() {
      return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {records[i].len()} values, fewer than {keys.len()} key parts"))
    }
    if i > 0 {
      let order = ref_compare_full(records[i - 1], records[i], keys, page_number)?
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are not strictly increasing"))
      }
    }
  }
  if records.len() > 0 {
    if bounds.has_lo {
      let order = ref_compare_full(records[0], bounds.lo, keys, page_number)?
      if order <= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are at or below the parent lower bound"))
      }
    }
    if bounds.has_hi {
      let order = ref_compare_full(records[records.len() - 1], bounds.hi, keys, page_number)?
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are at or above the parent upper bound"))
      }
    }
  }
  Ok(())
}

proc ref_index_decode(snapshot: cpage.Snapshot, number: Int, keys: List[ordering.KeyPart], bounds: KeyBound, max_payload: Int) -> Result[RefIndexPage, failure.DbError] {
  let image = source.read_page(snapshot, number)?
  let decoded = page.decode(image, number, snapshot.format.usable_size)?
  var records: List[List[value.Value]] = []
  match decoded.kind {
    page.LeafIndex => {
      for cell in decoded.cells {
        match cell {
          page.IndexLeaf(c) => {
            let full = payload.assemble_payload(snapshot, number, c.payload_size, c.local_payload, c.overflow_page, max_payload)?
            records += [ref_record(full, number)?]
          },
          else => return Err(failure.DbError.Corrupt(page: number, message: "non-index-leaf cell on a leaf index page")),
        }
      }
    },
    page.InteriorIndex => {
      for cell in decoded.cells {
        match cell {
          page.IndexInterior(c) => {
            let full = payload.assemble_payload(snapshot, number, c.payload_size, c.local_payload, c.overflow_page, max_payload)?
            records += [ref_record(full, number)?]
          },
          else => return Err(failure.DbError.Corrupt(page: number, message: "non-index-interior cell on an interior index page")),
        }
      }
      let right = decoded.right_child ?? 0
      if right <= 0 {
        return Err(failure.DbError.Corrupt(page: number, message: "interior index page has no right child"))
      }
    },
    else => return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not an index b-tree page")),
  }
  ref_validate_sequence(records, keys, bounds, number)?
  Ok(RefIndexPage(kind: decoded.kind, records: records))
}

pure ref_child_bounds(bounds: KeyBound, records: List[List[value.Value]], child_index: Int) -> KeyBound {
  var has_lo = bounds.has_lo
  var lo = bounds.lo
  var has_hi = bounds.has_hi
  var hi = bounds.hi
  if child_index > 0 {
    has_lo = true
    lo = records[child_index - 1]
  }
  if child_index < records.len() {
    has_hi = true
    hi = records[child_index]
  }
  KeyBound(has_lo: has_lo, lo: lo, has_hi: has_hi, hi: hi)
}

proc ref_ascend_candidate(stack: List[RefSeekFrame]) -> Bool {
  var pending = stack
  while pending.len() > 0 {
    let top = pending[pending.len() - 1]
    pending = pending[..pending.len() - 1]
    if top.has_candidate { return true }
  }
  false
}

proc ref_index_seek(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], target: List[value.Value], max_payload: Int) -> Result[Bool, failure.DbError] {
  if target.len() > keys.len() {
    return Err(failure.DbError.Mismatch(message: f"key prefix length {target.len()} exceeds {keys.len()} key parts"))
  }
  var stack: List[RefSeekFrame] = []
  var current = root
  var bounds = root_key_bound()
  loop {
    for frame in stack {
      if frame.page_number == current {
        return Err(failure.DbError.Corrupt(page: current, message: f"index tree path revisits page {current}"))
      }
    }
    let depth = stack.len() + 1
    if depth > tree.max_depth() {
      return Err(failure.DbError.Corrupt(page: current, message: f"index tree depth {depth} exceeds {tree.max_depth()}"))
    }
    let info = ref_index_decode(snapshot, current, keys, bounds, max_payload)?
    let records = info.records
    match info.kind {
      page.LeafIndex => {
        for record in records {
          let order = ref_compare_prefix(record, target, keys, current)?
          if order >= 0 { return Ok(true) }
        }
        return Ok(ref_ascend_candidate(stack))
      },
      page.InteriorIndex => {
        var chosen = records.len()
        var has_candidate = false
        var candidate: List[value.Value] = []
        var found = false
        for i in range(records.len()) {
          let order = ref_compare_prefix(records[i], target, keys, current)?
          if !found and order >= 0 {
            chosen = i
            has_candidate = true
            candidate = records[i]
            found = true
          }
        }
        let image = source.read_page(snapshot, current)?
        let decoded = page.decode(image, current, snapshot.format.usable_size)?
        var child = decoded.right_child ?? 0
        if chosen < records.len() {
          match decoded.cells[chosen] {
            page.IndexInterior(c) => { child = c.left_child },
            else => return Err(failure.DbError.Corrupt(page: current, message: "non-index-interior cell on an interior index page")),
          }
        }
        bounds = ref_child_bounds(bounds, records, chosen)
        stack += [RefSeekFrame(page_number: current, has_candidate: has_candidate, candidate: candidate)]
        current = child
      },
      else => return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not an index b-tree page")),
    }
  }
}

proc ref_index_child(decoded: page.BTreePage, count: Int, child_index: Int, page_number: Int) -> Result[Int, failure.DbError] {
  if child_index < count {
    match decoded.cells[child_index] {
      page.IndexInterior(c) => Ok(c.left_child),
      else => Err(failure.DbError.Corrupt(page: page_number, message: "non-index-interior cell on an interior index page")),
    }
  } else {
    let right = decoded.right_child ?? 0
    if right <= 0 {
      Err(failure.DbError.Corrupt(page: page_number, message: "interior index page has no right child"))
    } else {
      Ok(right)
    }
  }
}

proc ref_index_walk(snapshot: cpage.Snapshot, number: Int, keys: List[ordering.KeyPart], bounds: KeyBound, max_payload: Int) -> Result[Int] {
  let info = ref_index_decode(snapshot, number, keys, bounds, max_payload)?
  match info.kind {
    page.LeafIndex => Ok(info.records.len()),
    page.InteriorIndex => {
      let image = source.read_page(snapshot, number)?
      let decoded = page.decode(image, number, snapshot.format.usable_size)?
      let count = info.records.len()
      var total = info.records.len()
      var child_index = 0
      while child_index <= count {
        let child = ref_index_child(decoded, count, child_index, number)?
        let child_bounds = ref_child_bounds(bounds, info.records, child_index)
        total += (ref_index_walk(snapshot, child, keys, child_bounds, max_payload)?)
        child_index += 1
      }
      Ok(total)
    },
    else => Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not an index b-tree page")),
  }
}

proc ref_index_seek_scan_sub(snapshot: cpage.Snapshot, number: Int, keys: List[ordering.KeyPart], target: List[value.Value], bounds: KeyBound, max_payload: Int) -> Result[Int] {
  let info = ref_index_decode(snapshot, number, keys, bounds, max_payload)?
  match info.kind {
    page.LeafIndex => {
      var total = 0
      for record in info.records {
        let order = ref_compare_prefix(record, target, keys, number)?
        if order >= 0 { total += 1 }
      }
      Ok(total)
    },
    page.InteriorIndex => {
      let image = source.read_page(snapshot, number)?
      let decoded = page.decode(image, number, snapshot.format.usable_size)?
      let count = info.records.len()
      var total = 0
      var child_index = 0
      while child_index <= count {
        let child = ref_index_child(decoded, count, child_index, number)?
        let child_bounds = ref_child_bounds(bounds, info.records, child_index)
        total += (ref_index_seek_scan_sub(snapshot, child, keys, target, child_bounds, max_payload)?)
        child_index += 1
      }
      Ok(total)
    },
    else => Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not an index b-tree page")),
  }
}

proc ref_index_seek_scan_count(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], target: List[value.Value], max_payload: Int) -> Result[Int] {
  ref_index_seek_scan_sub(snapshot, root, keys, target, root_key_bound(), max_payload)
}

proc ref_index_write_check(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], values: List[value.Value], max_payload: Int) -> Result[Unit] {
  var current = root
  var bounds = root_key_bound()
  var depth = 1
  loop {
    if depth > tree.max_depth() {
      return Err(failure.DbError.Corrupt(page: current, message: f"index tree depth exceeds {tree.max_depth()}"))
    }
    let info = ref_index_decode(snapshot, current, keys, bounds, max_payload)?
    match info.kind {
      page.LeafIndex => return Ok(()),
      page.InteriorIndex => {
        let records = info.records
        var lo = 0
        var hi = records.len()
        while lo < hi {
          let mid = (lo + hi) / 2
          let order = ref_compare_full(records[mid], values, keys, current)?
          if order < 0 { lo = mid + 1 } else { hi = mid }
        }
        let chosen = lo
        let image = source.read_page(snapshot, current)?
        let decoded = page.decode(image, current, snapshot.format.usable_size)?
        let child = ref_index_child(decoded, records.len(), chosen, current)?
        bounds = ref_child_bounds(bounds, records, chosen)
        current = child
        depth += 1
      },
      else => return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not an index b-tree page")),
    }
  }
}

proc ref_table_decode(snapshot: cpage.Snapshot, number: Int, bounds: IntBound, max_payload: Int, check_bounds: Bool, check_records: Bool) -> Result[Unit, failure.DbError] {
  let image = source.read_page(snapshot, number)?
  let decoded = page.decode(image, number, snapshot.format.usable_size)?
  match decoded.kind {
    page.LeafTable => {
      var prev = 0
      var has_prev = false
      for cell in decoded.cells {
        match cell {
          page.TableLeaf(c) => {
            if has_prev and c.rowid <= prev {
              return Err(failure.DbError.Corrupt(page: number, message: "table leaf rowids are not strictly increasing"))
            }
            if check_bounds {
              if bounds.has_lo and c.rowid <= bounds.lo {
                return Err(failure.DbError.Corrupt(page: number, message: f"rowid {c.rowid} is below parent lower bound {bounds.lo}"))
              }
              if bounds.has_hi and c.rowid > bounds.hi {
                return Err(failure.DbError.Corrupt(page: number, message: f"rowid {c.rowid} is above parent upper bound {bounds.hi}"))
              }
            }
            prev = c.rowid
            has_prev = true
            if check_records {
              let full = payload.assemble_payload(snapshot, number, c.payload_size, c.local_payload, c.overflow_page, max_payload)?
              let _ = ref_record(full, number)?
            }
          },
          else => return Err(failure.DbError.Corrupt(page: number, message: "expected a table leaf cell")),
        }
      }
    },
    page.InteriorTable => {
      var prev = 0
      var has_prev = false
      for cell in decoded.cells {
        match cell {
          page.TableInterior(c) => {
            if has_prev and c.key <= prev {
              return Err(failure.DbError.Corrupt(page: number, message: "table interior keys are not strictly increasing"))
            }
            if check_bounds {
              if bounds.has_lo and c.key <= bounds.lo {
                return Err(failure.DbError.Corrupt(page: number, message: f"interior key {c.key} is below parent lower bound {bounds.lo}"))
              }
              if bounds.has_hi and c.key > bounds.hi {
                return Err(failure.DbError.Corrupt(page: number, message: f"interior key {c.key} is above parent upper bound {bounds.hi}"))
              }
            }
            prev = c.key
            has_prev = true
          },
          else => return Err(failure.DbError.Corrupt(page: number, message: "expected a table interior cell")),
        }
      }
      let right = decoded.right_child ?? 0
      if right <= 0 {
        return Err(failure.DbError.Corrupt(page: number, message: "interior table page has no right child"))
      }
    },
    else => return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not a table b-tree page")),
  }
  Ok(())
}

pure ref_table_child_bounds(bounds: IntBound, decoded: page.BTreePage, child_index: Int, page_number: Int) -> Result[IntBound, failure.DbError] {
  let n = decoded.cells.len()
  var has_lo = bounds.has_lo
  var lo = bounds.lo
  var has_hi = bounds.has_hi
  var hi = bounds.hi
  if child_index > 0 {
    match decoded.cells[child_index - 1] {
      page.TableInterior(c) => { has_lo = true; lo = c.key },
      else => return Err(failure.DbError.Corrupt(page: page_number, message: "expected a table interior cell")),
    }
  }
  if child_index < n {
    match decoded.cells[child_index] {
      page.TableInterior(c) => { has_hi = true; hi = c.key },
      else => return Err(failure.DbError.Corrupt(page: page_number, message: "expected a table interior cell")),
    }
  }
  Ok(IntBound(has_lo: has_lo, lo: lo, has_hi: has_hi, hi: hi))
}

proc ref_table_child(decoded: page.BTreePage, child_index: Int, page_number: Int) -> Result[Int, failure.DbError] {
  let n = decoded.cells.len()
  if child_index < n {
    match decoded.cells[child_index] {
      page.TableInterior(c) => Ok(c.left_child),
      else => Err(failure.DbError.Corrupt(page: page_number, message: "expected a table interior cell")),
    }
  } else {
    let right = decoded.right_child ?? 0
    if right <= 0 {
      Err(failure.DbError.Corrupt(page: page_number, message: "interior table page has no right child"))
    } else {
      Ok(right)
    }
  }
}

proc ref_table_choose(decoded: page.BTreePage, rowid: Int, page_number: Int) -> Result[Int, failure.DbError] {
  let n = decoded.cells.len()
  var chosen = n
  var found = false
  var i = 0
  while i < n {
    match decoded.cells[i] {
      page.TableInterior(c) => {
        if !found and c.key >= rowid {
          chosen = i
          found = true
        }
      },
      else => return Err(failure.DbError.Corrupt(page: page_number, message: "expected a table interior cell")),
    }
    i += 1
  }
  Ok(chosen)
}

proc ref_table_seek(snapshot: cpage.Snapshot, root: Int, rowid: Int, max_payload: Int) -> Result[Bool, failure.DbError] {
  var path: List[Int] = []
  var current = root
  var bounds = root_int_bound()
  loop {
    for seen in path {
      if seen == current {
        return Err(failure.DbError.Corrupt(page: current, message: f"table tree path revisits page {current}"))
      }
    }
    let depth = path.len() + 1
    if depth > tree.max_depth() {
      return Err(failure.DbError.Corrupt(page: current, message: f"table tree depth {depth} exceeds {tree.max_depth()}"))
    }
    ref_table_decode(snapshot, current, bounds, max_payload, true, true)?
    let image = source.read_page(snapshot, current)?
    let decoded = page.decode(image, current, snapshot.format.usable_size)?
    match decoded.kind {
      page.LeafTable => {
        for cell in decoded.cells {
          match cell {
            page.TableLeaf(c) => if c.rowid == rowid { return Ok(true) },
            else => {},
          }
        }
        return Ok(false)
      },
      page.InteriorTable => {
        let child_index = ref_table_choose(decoded, rowid, current)?
        let next_bounds = ref_table_child_bounds(bounds, decoded, child_index, current)?
        let child = ref_table_child(decoded, child_index, current)?
        path += [current]
        current = child
        bounds = next_bounds
      },
      else => return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not a table b-tree page")),
    }
  }
}

proc ref_table_walk(snapshot: cpage.Snapshot, root: Int, bounds: IntBound, max_payload: Int) -> Result[Int] {
  ref_table_decode(snapshot, root, bounds, max_payload, true, false)?
  let image = source.read_page(snapshot, root)?
  let decoded = page.decode(image, root, snapshot.format.usable_size)?
  match decoded.kind {
    page.LeafTable => Ok(decoded.cells.len()),
    page.InteriorTable => {
      let n = decoded.cells.len()
      var total = 0
      var i = 0
      while i <= n {
        let next_bounds = ref_table_child_bounds(bounds, decoded, i, root)?
        let child = ref_table_child(decoded, i, root)?
        total += (ref_table_walk(snapshot, child, next_bounds, max_payload)?)
        i += 1
      }
      Ok(total)
    },
    else => Err(failure.DbError.Corrupt(page: root, message: f"page {root} is not a table b-tree page")),
  }
}

proc ref_table_write_check(snapshot: cpage.Snapshot, root: Int, rowid: Int, max_payload: Int) -> Result[Unit] {
  var current = root
  var depth = 1
  loop {
    if depth > tree.max_depth() {
      return Err(failure.DbError.Corrupt(page: current, message: f"table tree depth exceeds {tree.max_depth()}"))
    }
    ref_table_decode(snapshot, current, root_int_bound(), max_payload, false, true)?
    let image = source.read_page(snapshot, current)?
    let decoded = page.decode(image, current, snapshot.format.usable_size)?
    match decoded.kind {
      page.LeafTable => return Ok(()),
      page.InteriorTable => {
        let child_index = ref_table_choose(decoded, rowid, current)?
        let child = ref_table_child(decoded, child_index, current)?
        current = child
        depth += 1
      },
      else => return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not a table b-tree page")),
    }
  }
}

proc actual_index_seek_sig(snapshot: cpage.Snapshot, keys: List[ordering.KeyPart], target: List[value.Value]) -> Str {
  match index.seek(snapshot, 2, keys, target, 1000) {
    Ok(found) => if found != null { "ok:found" } else { "ok:miss" },
    Err(error) => error_signature(error),
  }
}

proc actual_index_seek_scan_sig(snapshot: cpage.Snapshot, keys: List[ordering.KeyPart], target: List[value.Value]) -> Str {
  match collect_index_seek_records(snapshot, 2, keys, target, 1000) {
    Ok(count) => f"ok:{count}",
    Err(error) => error_signature(error),
  }
}

proc actual_index_scan_sig(snapshot: cpage.Snapshot, keys: List[ordering.KeyPart]) -> Str {
  match collect_index_scan_count(snapshot, 2, keys, 1000) {
    Ok(count) => f"ok:{count}",
    Err(error) => error_signature(error),
  }
}

proc actual_table_seek_sig(snapshot: cpage.Snapshot, rowid: Int) -> Str {
  match table.seek(snapshot, 2, rowid, 1000) {
    Ok(found) => if found != null { "ok:found" } else { "ok:miss" },
    Err(error) => error_signature(error),
  }
}

proc actual_table_scan_sig(snapshot: cpage.Snapshot) -> Str {
  match collect_table_scan_count(snapshot, 2, 1000) {
    Ok(count) => f"ok:{count}",
    Err(error) => error_signature(error),
  }
}

proc actual_index_insert_sig(snapshot: cpage.Snapshot, keys: List[ordering.KeyPart], key: Int) -> Str {
  match index_write.insert(snapshot, 2, keys, index_record(key)) {
    Ok(_) => "ok",
    Err(error) => error_signature(error),
  }
}

proc actual_index_delete_sig(snapshot: cpage.Snapshot, keys: List[ordering.KeyPart], key: Int) -> Str {
  match index_write.delete(snapshot, 2, keys, [value.SqlInt(key)]) {
    Ok(_) => "ok",
    Err(error) => error_signature(error),
  }
}

proc actual_table_insert_sig(snapshot: cpage.Snapshot, rowid: Int) -> Str {
  let encoded = match record.encode(table_record(rowid)) {
    Ok(data) => data,
    Err(error) => { return error_signature(error) },
  }
  match table_write.insert(snapshot, 2, rowid, encoded) {
    Ok(_) => "ok",
    Err(error) => error_signature(error),
  }
}

proc actual_table_delete_sig(snapshot: cpage.Snapshot, rowid: Int) -> Str {
  match table_write.delete(snapshot, 2, rowid) {
    Ok(_) => "ok",
    Err(error) => error_signature(error),
  }
}

proc ref_sig_from_result(result: Result[Int]) -> Str {
  match result {
    Ok(count) => f"ok:{count}",
    Err(error) => error_signature(error),
  }
}

proc ref_bool_sig(result: Result[Bool]) -> Str {
  match result {
    Ok(found) => if found { "ok:found" } else { "ok:miss" },
    Err(error) => error_signature(error),
  }
}

proc ref_unit_sig(result: Result[Unit]) -> Str {
  match result {
    Ok(_) => "ok",
    Err(error) => error_signature(error),
  }
}

proc assert_probe(name: Str, probe: Str, actual: Str, expect: Str) -> Result[Int] {
  assert actual == expect, f"{name}: {probe} fast={actual} validated={expect}"
  Ok(1)
}

proc check_index_cases(dir: Path, keys: List[ordering.KeyPart], cases: List[CorruptCase]) -> Result[Int] {
  var probes = 0
  for item in cases {
    let snapshot = write_case_snapshot(dir, item.name, item.pages)?
    probes += (assert_probe(item.name, "index.seek 1", actual_index_seek_sig(snapshot, keys, [value.SqlInt(1)]), ref_bool_sig(ref_index_seek(snapshot, 2, keys, [value.SqlInt(1)], 1000)))?)
    probes += (assert_probe(item.name, "index.seek 6", actual_index_seek_sig(snapshot, keys, [value.SqlInt(6)]), ref_bool_sig(ref_index_seek(snapshot, 2, keys, [value.SqlInt(6)], 1000)))?)
    probes += (assert_probe(item.name, "index.seek_scan", actual_index_seek_scan_sig(snapshot, keys, [value.SqlInt(1)]), ref_sig_from_result(ref_index_seek_scan_count(snapshot, 2, keys, [value.SqlInt(1)], 1000)))?)
    probes += (assert_probe(item.name, "index.scan", actual_index_scan_sig(snapshot, keys), ref_sig_from_result(ref_index_walk(snapshot, 2, keys, root_key_bound(), 1000)))?)
    probes += (assert_probe(item.name, "index_write.insert 0", actual_index_insert_sig(snapshot, keys, 0), ref_unit_sig(ref_index_write_check(snapshot, 2, keys, index_record(0), 1000)))?)
    probes += (assert_probe(item.name, "index_write.insert 8", actual_index_insert_sig(snapshot, keys, 8), ref_unit_sig(ref_index_write_check(snapshot, 2, keys, index_record(8), 1000)))?)
    probes += (assert_probe(item.name, "index_write.delete 1", actual_index_delete_sig(snapshot, keys, 1), ref_unit_sig(ref_index_write_check(snapshot, 2, keys, [value.SqlInt(1)], 1000)))?)
    probes += (assert_probe(item.name, "index_write.delete 6", actual_index_delete_sig(snapshot, keys, 6), ref_unit_sig(ref_index_write_check(snapshot, 2, keys, [value.SqlInt(6)], 1000)))?)
  }
  Ok(probes)
}

proc check_table_cases(dir: Path, cases: List[CorruptCase]) -> Result[Int] {
  var probes = 0
  for item in cases {
    let snapshot = write_case_snapshot(dir, item.name, item.pages)?
    probes += (assert_probe(item.name, "table.seek 1", actual_table_seek_sig(snapshot, 1), ref_bool_sig(ref_table_seek(snapshot, 2, 1, 1000)))?)
    probes += (assert_probe(item.name, "table.seek 6", actual_table_seek_sig(snapshot, 6), ref_bool_sig(ref_table_seek(snapshot, 2, 6, 1000)))?)
    probes += (assert_probe(item.name, "table.scan", actual_table_scan_sig(snapshot), ref_sig_from_result(ref_table_walk(snapshot, 2, root_int_bound(), 1000)))?)
    probes += (assert_probe(item.name, "table_write.insert 0", actual_table_insert_sig(snapshot, 0), ref_unit_sig(ref_table_write_check(snapshot, 2, 0, 1000)))?)
    probes += (assert_probe(item.name, "table_write.insert 8", actual_table_insert_sig(snapshot, 8), ref_unit_sig(ref_table_write_check(snapshot, 2, 8, 1000)))?)
    probes += (assert_probe(item.name, "table_write.delete 1", actual_table_delete_sig(snapshot, 1), ref_unit_sig(ref_table_write_check(snapshot, 2, 1, 1000)))?)
    probes += (assert_probe(item.name, "table_write.delete 6", actual_table_delete_sig(snapshot, 6), ref_unit_sig(ref_table_write_check(snapshot, 2, 6, 1000)))?)
  }
  Ok(probes)
}

proc actual_fast_page_sig(snapshot: cpage.Snapshot, number: Int) -> Str {
  match fast_page.read(snapshot, number) {
    Ok(raw) => f"ok:{raw.offsets.len()}",
    Err(error) => error_signature(error),
  }
}

proc validated_page_sig(snapshot: cpage.Snapshot, number: Int) -> Str {
  match source.read_page(snapshot, number) {
    Ok(image) => match page.decode(image, number, snapshot.format.usable_size) {
      Ok(decoded) => f"ok:{decoded.cells.len()}",
      Err(error) => error_signature(error),
    },
    Err(error) => error_signature(error),
  }
}

proc check_fast_page_cases(dir: Path, cases: List[CorruptCase]) -> Result[Int] {
  var probes = 0
  for item in cases {
    let snapshot = write_case_snapshot(dir, item.name, item.pages)?
    probes += (assert_probe(item.name, f"fast_page.read {item.page}", actual_fast_page_sig(snapshot, item.page), validated_page_sig(snapshot, item.page))?)
  }
  Ok(probes)
}

proc check_intact(dir: Path, keys: List[ordering.KeyPart]) -> Result[Int] {
  let index_pages = index_base_pages()?
  let table_pages = table_base_pages()?
  let index_path = dir / "intact_index.db"
  write_pages(index_path, index_pages)?
  let table_path = dir / "intact_table.db"
  write_pages(table_path, table_pages)?
  let ext_index = external_snapshot(index_path, 4)
  let int_index = internal_snapshot(index_pages)
  let ext_table = external_snapshot(table_path, 4)
  let int_table = internal_snapshot(table_pages)
  var probes = 0
  for snapshot in [ext_index, int_index] {
    probes += (assert_probe("intact", "index.seek 1", actual_index_seek_sig(snapshot, keys, [value.SqlInt(1)]), "ok:found")?)
    probes += (assert_probe("intact", "index.seek 2", actual_index_seek_sig(snapshot, keys, [value.SqlInt(2)]), "ok:found")?)
    probes += (assert_probe("intact", "index.seek 8", actual_index_seek_sig(snapshot, keys, [value.SqlInt(8)]), "ok:miss")?)
    probes += (assert_probe("intact", "index.seek_scan", actual_index_seek_scan_sig(snapshot, keys, [value.SqlInt(1)]), "ok:5")?)
    probes += (assert_probe("intact", "index.scan", actual_index_scan_sig(snapshot, keys), "ok:5")?)
    probes += (assert_probe("intact", "index_write.insert", actual_index_insert_sig(snapshot, keys, 2), "ok")?)
    probes += (assert_probe("intact", "index_write.delete", actual_index_delete_sig(snapshot, keys, 3), "ok")?)
  }
  for snapshot in [ext_table, int_table] {
    probes += (assert_probe("intact", "table.seek 1", actual_table_seek_sig(snapshot, 1), "ok:found")?)
    probes += (assert_probe("intact", "table.seek 5", actual_table_seek_sig(snapshot, 5), "ok:found")?)
    probes += (assert_probe("intact", "table.seek 8", actual_table_seek_sig(snapshot, 8), "ok:miss")?)
    probes += (assert_probe("intact", "table.scan", actual_table_scan_sig(snapshot), "ok:4")?)
    probes += (assert_probe("intact", "table_write.insert", actual_table_insert_sig(snapshot, 4), "ok")?)
    probes += (assert_probe("intact", "table_write.delete", actual_table_delete_sig(snapshot, 6), "ok")?)
  }
  let ext_index_inserted = index_write.insert(ext_index, 2, keys, index_record(2))?
  let int_index_inserted = index_write.insert(int_index, 2, keys, index_record(2))?
  let ext_index_deleted = index_write.delete(ext_index, 2, keys, [value.SqlInt(1)])?
  let int_index_deleted = index_write.delete(int_index, 2, keys, [value.SqlInt(1)])?
  for page_number in [2, 3, 4] {
    assert (source.read_page(ext_index_inserted, page_number)?) == (source.read_page(int_index_inserted, page_number)?), f"index insert page {page_number} images agree"
    assert (source.read_page(ext_index_deleted, page_number)?) == (source.read_page(int_index_deleted, page_number)?), f"index delete page {page_number} images agree"
    probes += 2
  }
  let ext_table_inserted = table_write.insert(ext_table, 2, 4, record.encode(table_record(4))?)?
  let int_table_inserted = table_write.insert(int_table, 2, 4, record.encode(table_record(4))?)?
  let ext_table_deleted = table_write.delete(ext_table, 2, 1)?
  let int_table_deleted = table_write.delete(int_table, 2, 1)?
  for page_number in [2, 3, 4] {
    assert (source.read_page(ext_table_inserted, page_number)?) == (source.read_page(int_table_inserted, page_number)?), f"table insert page {page_number} images agree"
    assert (source.read_page(ext_table_deleted, page_number)?) == (source.read_page(int_table_deleted, page_number)?), f"table delete page {page_number} images agree"
    probes += 2
  }
  Ok(probes)
}

proc check_trust_boundary(dir: Path, keys: List[ordering.KeyPart]) -> Result[Int] {
  let leaf = index_leaf_image(3, [1, 2, 3, 4, 5])?
  let cell3 = pointer_offset(leaf, 3)
  let corrupt_leaf = patch_bytes(leaf, cell3 + 1, 10)
  var pages: List[Bytes] = []
  pages += [page_one(4)?]
  pages += [index_interior_image(2, [6], [3], 4)?]
  pages += [leaf]
  pages += [index_leaf_image(4, [7, 8])?]
  let corrupt_pages = with_page(pages, 3, corrupt_leaf)
  let file_path = dir / "boundary.db"
  write_pages(file_path, corrupt_pages)?
  let external = external_snapshot(file_path, 4)
  let internal = internal_snapshot(corrupt_pages)
  assert source.page_is_internal(external, 3) == false, "a file page is external"
  assert source.page_is_internal(internal, 3) == true, "an overlay page is internal"
  let ext_read = fast_page.read(external, 3)?
  assert ext_read.internal == false, "external page is marked untrusted"
  let int_read = fast_page.read(internal, 3)?
  assert int_read.internal == true, "internal page is marked trusted"
  let int_found = index.seek(internal, 2, keys, [value.SqlInt(1)], 1000)?
  assert int_found != null, "trusted internal leaf takes the lazy path without decoding the off-path cell"
  let ext_seek = match index.seek(external, 2, keys, [value.SqlInt(1)], 1000) {
    Err(failure.DbError.Corrupt {page: 3, ..}) => true,
    else => false,
  }
  assert ext_seek, "external seek validates every record on the page, including the off-path cell"
  let ext_scan = match collect_index_scan_count(external, 2, keys, 1000) {
    Err(failure.DbError.Corrupt {page: 3, ..}) => true,
    else => false,
  }
  assert ext_scan, "external scan rejects the off-path record corruption"
  let internal_insert = index_write.insert(internal, 2, keys, index_record(0))
  let internal_ok = match internal_insert {
    Ok(_) => true,
    Err(_) => false,
  }
  assert internal_ok, "trusted internal insert takes the lazy path and does not decode the off-path cell"
  let external_insert = index_write.insert(external, 2, keys, index_record(0))
  let external_rejected = match external_insert {
    Err(failure.DbError.Corrupt {page: 3, ..}) => true,
    else => false,
  }
  assert external_rejected, "external insert validates every record on the page before mutation"
  let local_hit = index_write.insert(internal_snapshot(corrupt_pages), 2, keys, index_record(4))
  let local_rejected = match local_hit {
    Err(failure.DbError.Corrupt {page: 3, ..}) => true,
    else => false,
  }
  assert local_rejected, "trusted internal insert still checks the cells its search touches"
  Ok(11)
}

proc table_leaf_page_numbers(snapshot: cpage.Snapshot, root: Int) -> Result[List[Int]] {
  var leaves: List[Int] = []
  var queue: List[Int] = [root]
  var visited: List[Int] = []
  while queue.len() > 0 {
    let current = queue[0]
    queue = queue[1..]
    var seen = false
    for item in visited {
      if item == current { seen = true }
    }
    if seen { continue }
    visited += [current]
    let image = source.read_page(snapshot, current)?
    let decoded = page.decode(image, current, snapshot.format.usable_size)?
    match decoded.kind {
      page.LeafTable => leaves += [current],
      page.InteriorTable => {
        for cell in decoded.cells {
          match cell {
            page.TableInterior(c) => queue += [c.left_child],
            else => {},
          }
        }
        queue += [decoded.right_child ?? 0]
      },
      else => {},
    }
  }
  Ok(leaves)
}

proc check_sqlite_corruption(dir: Path) -> Result[Int] {
  let path = dir / "sqlite_source.db"
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, body TEXT, code INTEGER)")?
  let _ = db.execute("CREATE INDEX idx_code ON t(code)")?
  for i in range(1, 120) {
    let _ = db.execute(f"INSERT INTO t VALUES ({i}, 'body{i}', {(i * 37) % 97})")?
  }
  var root = 0
  let root_result = db.query("SELECT rootpage FROM sqlite_master WHERE name = 't'")?
  if root_result.rows.len() == 1 {
    let dynamic: Any = root_result.rows[0][0]
    if dynamic is Int { root = dynamic }
  }
  var clean_rows = -1
  let count_result = db.query("SELECT count(*) FROM t")?
  if count_result.rows.len() == 1 {
    let dynamic: Any = count_result.rows[0][0]
    if dynamic is Int { clean_rows = dynamic }
  }
  db.close()
  assert root >= 2, "sqlite table root page is known"
  let clean = source.open_quiescent(path)?
  var clean_count = 0
  for row in table.scan(clean, root, tree.Forward, null, 1000000) {
    let _ = row.rowid
    clean_count += 1
  }
  assert clean_count == clean_rows, "clean external sqlite file scans every row through the validated path"
  let leaves = table_leaf_page_numbers(clean, root)?
  assert leaves.len() > 0, "the table has a leaf page"
  let target_leaf = leaves[leaves.len() - 1]
  let meta = fs.stat(path)?
  let full = bytes.read_at(path, offset: 0, length: meta.size, regular: true)?
  let leaf_offset = (target_leaf - 1) * clean.format.page_size + 8
  let corrupt_file = replace_bytes(full, leaf_offset, [0, 0])
  let corrupt_path = dir / "sqlite_corrupt.db"
  corrupt_path.write(corrupt_file)?
  let corrupt_snapshot = external_snapshot(corrupt_path, clean.page_count)
  let actual = match collect_table_scan_count(corrupt_snapshot, root, 1000000) {
    Ok(count) => f"ok:{count}",
    Err(error) => error_signature(error),
  }
  let expected_prefix = f"corrupt:{target_leaf}:"
  assert actual.starts_with(expected_prefix), f"corrupted external sqlite leaf {target_leaf} is Corrupt naming the page, got {actual}"
  let oracle_rejected = match sqlite.open(corrupt_path) {
    Err(_) => true,
    Ok(oracle) => {
      let outcome = oracle.query("PRAGMA integrity_check")
      oracle.close()
      match outcome {
        Err(_) => true,
        Ok(result) => {
          var not_ok = result.rows.len() != 1
          if result.rows.len() == 1 {
            let cell: Any = result.rows[0][0]
            if cell is Str {
              let text: Str = cell
              if text != "ok" { not_ok = true }
            } else {
              not_ok = true
            }
          }
          not_ok
        },
      }
    },
  }
  assert oracle_rejected, "sqlite integrity_check also rejects the corrupted leaf page"
  Ok(3)
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  let keys = [ordering.KeyPart(collation: value.Binary, descending: false)]
  let index_cases = index_corrupt_cases()?
  let table_cases = table_corrupt_cases()?
  var probes = 0
  probes += (check_fast_page_cases(dir, index_cases)?)
  probes += (check_fast_page_cases(dir, table_cases)?)
  probes += (check_index_cases(dir, keys, index_cases)?)
  probes += (check_table_cases(dir, table_cases)?)
  probes += (check_intact(dir, keys)?)
  probes += (check_trust_boundary(dir, keys)?)
  probes += (check_sqlite_corruption(dir)?)
  print f"corruption_boundary index_cases={index_cases.len()} table_cases={table_cases.len()} probes={probes} disagreements=0"
  print "corruption_boundary reference ok"
}
