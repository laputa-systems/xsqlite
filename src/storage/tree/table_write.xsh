##! Rowid table B-tree writer. Every operation returns the next snapshot: insert adds or replaces a row, delete removes one, create_root allocates an empty table root and clear empties a tree and frees its pages. The root page number never changes; splitting the root moves its content into a new child and writes an interior page at the root. Overflow chains are allocated and freed with the row that owns them. Split and delete keep table interior keys equal to the largest rowid in their left child and leave no interior page without cells. Insert and delete decode page headers and the cells their binary search touches, validating local rowid order and parent bounds on the path; a page read from the database file (not an in-memory overlay page) is validated over its whole image, every leaf cell record and its rowid or interior key order before mutation; the structure walks validate every page.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.storage.codec.page as pagecodec
use src.storage.space
use src.storage.tree.fast_page
use src.storage.tree.page_image
use src.storage.tree.payload
use src.storage.tree.record_fast
use src.storage.tree.source
use src.storage.tree.types as tree

type InsertDone = {snapshot: page.Snapshot, has_split: Bool, split_left: Int, split_right: Int, split_key: Int}
type Chain = {snapshot: page.Snapshot, first: Int}
type CellMade = {snapshot: page.Snapshot, cell: pagecodec.TableLeafCell}

const MAX_RECORD_BYTES = 9223372036854775807

enum DeleteKind { Unchanged, Content, Replace, Gone }

type DeleteStep = {
  snapshot: page.Snapshot,
  removed: Bool,
  kind: DeleteKind,
  adopt: Int,
  max_changed: Bool,
  max_after: Int,
}

pure default_limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 0, sql_bytes: 0, expression_depth: 0, compound_terms: 0, columns: 0, parameters: 0, trigger_depth: 0, dirty_pages: 1000, sort_rows: 0)
}

## Allocates one page and writes an empty table leaf root there, returning the next snapshot and the root page number.
export proc create_root(snapshot: page.Snapshot, limits: transaction.Limits = default_limits()) -> Result[page.Allocated, failure.DbError] {
  let allocated = space.allocate(snapshot, limits)?
  let content = pagecodec.PageContent(kind: pagecodec.LeafTable, cells: [], right_child: null)
  let written = write_page(allocated.snapshot, allocated.page, content, limits)?
  Ok(page.Allocated(snapshot: written, page: allocated.page))
}

## Inserts rowid with record into the table b-tree at root, replacing an existing row with the same rowid. Returns the next snapshot; root stays the same page number.
export proc insert(snapshot: page.Snapshot, root: Int, rowid: Int, record: Bytes, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  let done = insert_into(snapshot, root, rowid, record, 1, limits)?
  if !done.has_split { return Ok(done.snapshot) }
  let left_content = page_content(read_decoded(done.snapshot, root)?)
  let allocated = space.allocate(done.snapshot, limits)?
  let moved = write_page(allocated.snapshot, allocated.page, left_content, limits)?
  var cells: List[pagecodec.Cell] = []
  cells += [pagecodec.TableInterior(pagecodec.TableInteriorCell(left_child: allocated.page, key: done.split_key))]
  let root_content = pagecodec.PageContent(kind: pagecodec.InteriorTable, cells: cells, right_child: done.split_right)
  write_page(moved, root, root_content, limits)
}

## Deletes the row with rowid from the table b-tree at root when present. Returns the next snapshot unchanged when the row is absent.
export proc delete(snapshot: page.Snapshot, root: Int, rowid: Int, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  let step = delete_from(snapshot, root, rowid, true, 1, limits)?
  if !step.removed { return Ok(step.snapshot) }
  match step.kind {
    Content => Ok(step.snapshot)
    Unchanged => Ok(step.snapshot)
    Gone => {
      let content = pagecodec.PageContent(kind: pagecodec.LeafTable, cells: [], right_child: null)
      write_page(step.snapshot, root, content, limits)
    }
    Replace => {
      let adopt = step.adopt
      if adopt == root or adopt < 2 or adopt > step.snapshot.page_count {
        return Err(failure.DbError.Corrupt(page: root, message: f"table root adopts page {adopt}"))
      }
      let adopt_content = page_content(read_decoded(step.snapshot, adopt)?)
      let moved = write_page(step.snapshot, root, adopt_content, limits)?
      space.free(moved, adopt, limits)
    }
  }
}

## Frees every page below root and every overflow page in the tree, then writes an empty table leaf page at root. Root stays the same page number.
export proc clear(snapshot: page.Snapshot, root: Int, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  let pages = collect_tree_pages(snapshot, root)?
  var current = snapshot
  for number in pages {
    if number != root {
      current = space.free(current, number, limits)?
    }
  }
  let content = pagecodec.PageContent(kind: pagecodec.LeafTable, cells: [], right_child: null)
  write_page(current, root, content, limits)
}

proc check_table_local(number: Int, before: Int?, after: Int?) -> Result[Unit, failure.DbError] {
  let before_opt = before
  let after_opt = after
  if before_opt != null and after_opt != null {
    let left = before_opt ?? 0
    let right = after_opt ?? 0
    if right <= left {
      return Err(failure.DbError.Corrupt(page: number, message: "table leaf rowids are not strictly increasing"))
    }
  }
  Ok(())
}

proc validate_external_page(snapshot: page.Snapshot, number: Int, raw: fast_page.RawPage) -> Result[Unit, failure.DbError] {
  let count = raw.ncell
  match raw.kind {
    pagecodec.LeafTable => {
      var prev = 0
      var has_prev = false
      for i in range(count) {
        let rowid = fast_page.table_leaf_rowid(raw, i)?
        if has_prev and rowid <= prev {
          return Err(failure.DbError.Corrupt(page: number, message: "table leaf rowids are not strictly increasing"))
        }
        prev = rowid
        has_prev = true
        let cell = fast_page.table_leaf_cell(raw, i)?
        let record = payload.assemble_payload(snapshot, number, cell.payload_size, cell.local_payload, cell.overflow_page, MAX_RECORD_BYTES)?
        match record_fast.decode(record) {
          Ok(_) => {},
          Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: number, message: message)) },
          Err(other) => { return Err(other) },
        }
      }
    },
    pagecodec.InteriorTable => {
      var prev = 0
      var has_prev = false
      for i in range(count) {
        let key = (fast_page.table_interior_cell(raw, i)?).key
        if has_prev and key <= prev {
          return Err(failure.DbError.Corrupt(page: number, message: "table interior keys are not strictly increasing"))
        }
        prev = key
        has_prev = true
      }
    },
    else => return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not a table b-tree page")),
  }
  Ok(())
}

proc insert_into(snapshot: page.Snapshot, number: Int, rowid: Int, record: Bytes, depth: Int, limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  if depth > tree.max_depth() {
    return Err(failure.DbError.Corrupt(page: number, message: f"table tree depth exceeds {tree.max_depth()}"))
  }
  let raw = fast_page.read(snapshot, number)?
  if !raw.internal {
    validate_external_page(snapshot, number, raw)?
  }
  match raw.kind {
    pagecodec.LeafTable => insert_leaf(raw, snapshot, number, rowid, record, limits)
    pagecodec.InteriorTable => insert_interior(raw, snapshot, number, rowid, record, depth, limits)
    else => Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not a table b-tree page"))
  }
}

proc insert_leaf(raw: fast_page.RawPage, snapshot: page.Snapshot, number: Int, rowid: Int, record: Bytes, limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  let n = raw.ncell
  var lo = 0
  var hi = n
  while lo < hi {
    let mid = (lo + hi) / 2
    let candidate = fast_page.table_leaf_rowid(raw, mid)?
    if candidate < rowid { lo = mid + 1 } else { hi = mid }
  }
  let position = lo
  let replacing = position < n and fast_page.table_leaf_rowid(raw, position)? == rowid
  var before: Int? = null
  var after: Int? = null
  if position > 0 and position < n {
    before = fast_page.table_leaf_rowid(raw, position - 1)?
    after = fast_page.table_leaf_rowid(raw, position)?
  } else if position >= n and n > 1 {
    before = fast_page.table_leaf_rowid(raw, n - 2)?
    after = fast_page.table_leaf_rowid(raw, n - 1)?
  } else if position == 0 and n > 1 {
    before = fast_page.table_leaf_rowid(raw, 0)?
    after = fast_page.table_leaf_rowid(raw, 1)?
  }
  check_table_local(number, before, after)?
  var current = snapshot
  if replacing {
    let old = fast_page.table_leaf_cell(raw, position)?
    if old.overflow_page != null {
      current = free_overflow(current, old.overflow_page ?? 0, limits)?
    }
  }
  let made = make_leaf_cell(current, rowid, record, limits)?
  current = made.snapshot
  var prefix: Bytes? = null
  if number == 1 { prefix = fast_page.header_prefix(current, number)? }
  let encoded_opt = fast_page.encode_table_leaf_updated(raw, number, snapshot.format.page_size, snapshot.format.usable_size, prefix, position, replacing, rowid, made.cell.payload_size, made.cell.local_payload, made.cell.overflow_page)?
  if encoded_opt != null {
    let encoded = encoded_opt ?? b""
    let next = space.put_page(current, number, encoded, limits)?
    return Ok(InsertDone(snapshot: next, has_split: false, split_left: 0, split_right: 0, split_key: 0))
  }
  var updated: List[pagecodec.TableLeafCell] = []
  for i in range(n) {
    if i == position {
      updated += [made.cell]
      if !replacing {
        updated += [fast_page.table_leaf_cell(raw, i)?]
      }
    } else {
      updated += [fast_page.table_leaf_cell(raw, i)?]
    }
  }
  if position == n {
    updated += [made.cell]
  }
  write_leaf_or_split(current, number, updated, limits)
}

proc check_table_interior_local(number: Int, before: Int?, after: Int?) -> Result[Unit, failure.DbError] {
  let before_opt = before
  let after_opt = after
  if before_opt != null and after_opt != null {
    let left = before_opt ?? 0
    let right = after_opt ?? 0
    if right <= left {
      return Err(failure.DbError.Corrupt(page: number, message: "table interior keys are not strictly increasing"))
    }
  }
  Ok(())
}

proc insert_interior(raw: fast_page.RawPage, snapshot: page.Snapshot, number: Int, rowid: Int, record: Bytes, depth: Int, limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  let n = raw.ncell
  let right = raw.right_child ?? 0
  if right <= 0 {
    return Err(failure.DbError.Corrupt(page: number, message: "interior table page has no right child"))
  }
  var lo = 0
  var hi = n
  while lo < hi {
    let mid = (lo + hi) / 2
    let key = (fast_page.table_interior_cell(raw, mid)?).key
    if key < rowid { lo = mid + 1 } else { hi = mid }
  }
  let j = lo
  var before: Int? = null
  var after: Int? = null
  if j > 0 and j < n {
    before = (fast_page.table_interior_cell(raw, j - 1)?).key
    after = (fast_page.table_interior_cell(raw, j)?).key
  } else if j >= n and n > 1 {
    before = (fast_page.table_interior_cell(raw, n - 2)?).key
    after = (fast_page.table_interior_cell(raw, n - 1)?).key
  } else if j == 0 and n > 1 {
    before = (fast_page.table_interior_cell(raw, 0)?).key
    after = (fast_page.table_interior_cell(raw, 1)?).key
  }
  check_table_interior_local(number, before, after)?
  var child = right
  if j < n {
    child = (fast_page.table_interior_cell(raw, j)?).left_child
  }
  let done = insert_into(snapshot, child, rowid, record, depth + 1, limits)?
  if !done.has_split {
    return Ok(InsertDone(snapshot: done.snapshot, has_split: false, split_left: 0, split_right: 0, split_key: 0))
  }
  var updated: List[pagecodec.TableInteriorCell] = []
  var new_right = right
  if j < n {
    for i in range(n) {
      if i == j {
        updated += [pagecodec.TableInteriorCell(left_child: done.split_left, key: done.split_key)]
        updated += [pagecodec.TableInteriorCell(left_child: done.split_right, key: (fast_page.table_interior_cell(raw, i)?).key)]
      } else {
        updated += [fast_page.table_interior_cell(raw, i)?]
      }
    }
  } else {
    for i in range(n) {
      updated += [fast_page.table_interior_cell(raw, i)?]
    }
    updated += [pagecodec.TableInteriorCell(left_child: done.split_left, key: done.split_key)]
    new_right = done.split_right
  }
  write_interior_or_split(done.snapshot, number, updated, new_right, limits)
}

proc write_leaf_or_split(snapshot: page.Snapshot, number: Int, cells: List[pagecodec.TableLeafCell], limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  let sizes = leaf_sizes(cells)
  let usable = snapshot.format.usable_size
  let offset = pagecodec.header_offset(number)
  if fits(sizes, offset, 8, usable) {
    let written = write_page(snapshot, number, leaf_page_content(cells), limits)?
    return Ok(InsertDone(snapshot: written, has_split: false, split_left: 0, split_right: 0, split_key: 0))
  }
  split_leaf(snapshot, number, cells, sizes, limits)
}

proc split_leaf(snapshot: page.Snapshot, number: Int, cells: List[pagecodec.TableLeafCell], sizes: List[Int], limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  let usable = snapshot.format.usable_size
  let offset = pagecodec.header_offset(number)
  let k = split_index_leaf(sizes, offset, usable)
  if k < 0 {
    return Err(failure.DbError.TooBig(message: "row does not fit in a table leaf page"))
  }
  var left: List[pagecodec.TableLeafCell] = []
  var right: List[pagecodec.TableLeafCell] = []
  for i in range(cells.len()) {
    if i < k {
      left += [cells[i]]
    } else {
      right += [cells[i]]
    }
  }
  let written_left = write_page(snapshot, number, leaf_page_content(left), limits)?
  let allocated = space.allocate(written_left, limits)?
  let written_right = write_page(allocated.snapshot, allocated.page, leaf_page_content(right), limits)?
  let last = left[left.len() - 1]
  Ok(InsertDone(snapshot: written_right, has_split: true, split_left: number, split_right: allocated.page, split_key: last.rowid))
}

proc write_interior_or_split(snapshot: page.Snapshot, number: Int, cells: List[pagecodec.TableInteriorCell], right: Int, limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  let sizes = interior_sizes(cells)
  let usable = snapshot.format.usable_size
  let offset = pagecodec.header_offset(number)
  if fits(sizes, offset, 12, usable) {
    let written = write_page(snapshot, number, interior_page_content(cells, right), limits)?
    return Ok(InsertDone(snapshot: written, has_split: false, split_left: 0, split_right: 0, split_key: 0))
  }
  split_interior(snapshot, number, cells, right, sizes, limits)
}

proc split_interior(snapshot: page.Snapshot, number: Int, cells: List[pagecodec.TableInteriorCell], right: Int, sizes: List[Int], limits: transaction.Limits) -> Result[InsertDone, failure.DbError] {
  let usable = snapshot.format.usable_size
  let offset = pagecodec.header_offset(number)
  let n = cells.len()
  let m = split_index_interior(sizes, offset, usable)
  if m < 0 {
    return Err(failure.DbError.TooBig(message: "interior table page cannot split into two non-empty pages"))
  }
  var left: List[pagecodec.TableInteriorCell] = []
  var right_cells: List[pagecodec.TableInteriorCell] = []
  for i in range(n) {
    if i < m {
      left += [cells[i]]
    } else if i > m {
      right_cells += [cells[i]]
    }
  }
  let promoted = cells[m].key
  let left_right = cells[m].left_child
  let written_left = write_page(snapshot, number, interior_page_content(left, left_right), limits)?
  let allocated = space.allocate(written_left, limits)?
  let written_right = write_page(allocated.snapshot, allocated.page, interior_page_content(right_cells, right), limits)?
  Ok(InsertDone(snapshot: written_right, has_split: true, split_left: number, split_right: allocated.page, split_key: promoted))
}

proc delete_from(snapshot: page.Snapshot, number: Int, rowid: Int, is_root: Bool, depth: Int, limits: transaction.Limits) -> Result[DeleteStep, failure.DbError] {
  if depth > tree.max_depth() {
    return Err(failure.DbError.Corrupt(page: number, message: f"table tree depth exceeds {tree.max_depth()}"))
  }
  let raw = fast_page.read(snapshot, number)?
  if !raw.internal {
    validate_external_page(snapshot, number, raw)?
  }
  match raw.kind {
    pagecodec.LeafTable => delete_leaf_fast(raw, snapshot, number, rowid, is_root, limits)
    pagecodec.InteriorTable => delete_interior(raw, snapshot, number, rowid, depth, limits),
    else => Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not a table b-tree page"))
  }
}

proc delete_leaf_fast(raw: fast_page.RawPage, snapshot: page.Snapshot, number: Int, rowid: Int, is_root: Bool, limits: transaction.Limits) -> Result[DeleteStep, failure.DbError] {
  let n = raw.ncell
  var lo = 0
  var hi = n
  while lo < hi {
    let mid = (lo + hi) / 2
    let candidate = fast_page.table_leaf_rowid(raw, mid)?
    if candidate < rowid { lo = mid + 1 } else { hi = mid }
  }
  let position = lo
  var found = false
  if position < n {
    found = fast_page.table_leaf_rowid(raw, position)? == rowid
  }
  if n > 1 {
    var before_index = 0
    var after_index = 1
    if position > 0 and position < n {
      before_index = position - 1
      after_index = position
    } else if position >= n {
      before_index = n - 2
      after_index = n - 1
    }
    let left_rowid = fast_page.table_leaf_rowid(raw, before_index)?
    let right_rowid = fast_page.table_leaf_rowid(raw, after_index)?
    if right_rowid <= left_rowid {
      return Err(failure.DbError.Corrupt(page: number, message: "table leaf rowids are not strictly increasing"))
    }
  }
  if !found {
    return Ok(DeleteStep(snapshot: snapshot, removed: false, kind: Unchanged, adopt: 0, max_changed: false, max_after: 0))
  }
  let old = fast_page.table_leaf_cell(raw, position)?
  var current = snapshot
  if old.overflow_page != null {
    current = free_overflow(current, old.overflow_page ?? 0, limits)?
  }
  if n == 1 and !is_root {
    return Ok(DeleteStep(snapshot: current, removed: true, kind: Gone, adopt: 0, max_changed: true, max_after: 0))
  }
  var max_changed = false
  var max_after = 0
  if n > 1 {
    let new_last = if position == n - 1 { fast_page.table_leaf_rowid(raw, n - 2)? } else { fast_page.table_leaf_rowid(raw, n - 1)? }
    let old_last = if position == n - 1 { rowid } else { fast_page.table_leaf_rowid(raw, n - 1)? }
    max_after = new_last
    max_changed = new_last != old_last
  }
  var prefix: Bytes? = null
  if number == 1 { prefix = fast_page.header_prefix(current, number)? }
  let encoded_opt = fast_page.encode_table_leaf_removed(raw, number, snapshot.format.page_size, snapshot.format.usable_size, prefix, position)?
  if encoded_opt != null {
    let encoded = encoded_opt ?? b""
    let written = space.put_page(current, number, encoded, limits)?
    if n == 1 { return Ok(DeleteStep(snapshot: written, removed: true, kind: Content, adopt: 0, max_changed: true, max_after: 0)) }
    return Ok(DeleteStep(snapshot: written, removed: true, kind: Content, adopt: 0, max_changed: max_changed, max_after: max_after))
  }
  var remaining: List[pagecodec.TableLeafCell] = []
  for i in range(n) {
    if i != position { remaining += [fast_page.table_leaf_cell(raw, i)?] }
  }
  if remaining.len() == 0 and !is_root {
    return Ok(DeleteStep(snapshot: current, removed: true, kind: Gone, adopt: 0, max_changed: true, max_after: 0))
  }
  let written = write_page(current, number, leaf_page_content(remaining), limits)?
  if remaining.len() == 0 {
    return Ok(DeleteStep(snapshot: written, removed: true, kind: Content, adopt: 0, max_changed: true, max_after: 0))
  }
  return Ok(DeleteStep(snapshot: written, removed: true, kind: Content, adopt: 0, max_changed: max_changed, max_after: max_after))
}

proc raw_interior_cells(raw: fast_page.RawPage) -> Result[List[pagecodec.TableInteriorCell], failure.DbError] {
  var out: List[pagecodec.TableInteriorCell] = []
  let n = raw.ncell
  var i = 0
  while i < n {
    out += [fast_page.table_interior_cell(raw, i)?]
    i += 1
  }
  Ok(out)
}

proc delete_interior(raw: fast_page.RawPage, snapshot: page.Snapshot, number: Int, rowid: Int, depth: Int, limits: transaction.Limits) -> Result[DeleteStep, failure.DbError] {
  let n = raw.ncell
  let right = raw.right_child ?? 0
  if right <= 0 {
    return Err(failure.DbError.Corrupt(page: number, message: "interior table page has no right child"))
  }
  var lo = 0
  var hi = n
  while lo < hi {
    let mid = (lo + hi) / 2
    let key = (fast_page.table_interior_cell(raw, mid)?).key
    if key < rowid { lo = mid + 1 } else { hi = mid }
  }
  let j = lo
  var before: Int? = null
  var after: Int? = null
  if j > 0 and j < n {
    before = (fast_page.table_interior_cell(raw, j - 1)?).key
    after = (fast_page.table_interior_cell(raw, j)?).key
  } else if j >= n and n > 1 {
    before = (fast_page.table_interior_cell(raw, n - 2)?).key
    after = (fast_page.table_interior_cell(raw, n - 1)?).key
  } else if j == 0 and n > 1 {
    before = (fast_page.table_interior_cell(raw, 0)?).key
    after = (fast_page.table_interior_cell(raw, 1)?).key
  }
  check_table_interior_local(number, before, after)?
  var child = right
  if j < n {
    child = (fast_page.table_interior_cell(raw, j)?).left_child
  }
  let step = delete_from(snapshot, child, rowid, false, depth + 1, limits)?
  if !step.removed {
    return Ok(DeleteStep(snapshot: step.snapshot, removed: false, kind: Unchanged, adopt: 0, max_changed: false, max_after: 0))
  }
  match step.kind {
    Unchanged => Ok(DeleteStep(snapshot: step.snapshot, removed: false, kind: Unchanged, adopt: 0, max_changed: false, max_after: 0))
    Content => {
      if j < n {
        if step.max_changed {
          let cells = raw_interior_cells(raw)?
          var updated: List[pagecodec.TableInteriorCell] = []
          for i in range(n) {
            if i == j {
              updated += [pagecodec.TableInteriorCell(left_child: cells[i].left_child, key: step.max_after)]
            } else {
              updated += [cells[i]]
            }
          }
          let written = write_page(step.snapshot, number, interior_page_content(updated, right), limits)?
          return Ok(DeleteStep(snapshot: written, removed: true, kind: Content, adopt: 0, max_changed: false, max_after: 0))
        }
        return Ok(DeleteStep(snapshot: step.snapshot, removed: true, kind: Content, adopt: 0, max_changed: false, max_after: 0))
      }
      return Ok(DeleteStep(snapshot: step.snapshot, removed: true, kind: Content, adopt: 0, max_changed: step.max_changed, max_after: step.max_after))
    }
    Replace => {
      let adopt = step.adopt
      let page_size = step.snapshot.format.page_size
      if adopt < 2 or adopt > step.snapshot.page_count or adopt == child or adopt == number or pagecodec.is_lock_byte_page(adopt, page_size) {
        return Err(failure.DbError.Corrupt(page: number, message: f"table page adopts invalid page {adopt}"))
      }
      let freed = space.free(step.snapshot, child, limits)?
      let cells = raw_interior_cells(raw)?
      if j < n {
        var updated: List[pagecodec.TableInteriorCell] = []
        for i in range(n) {
          if i == j {
            var key = cells[i].key
            if step.max_changed {
              key = step.max_after
            }
            updated += [pagecodec.TableInteriorCell(left_child: adopt, key: key)]
          } else {
            updated += [cells[i]]
          }
        }
        let written = write_page(freed, number, interior_page_content(updated, right), limits)?
        return Ok(DeleteStep(snapshot: written, removed: true, kind: Content, adopt: 0, max_changed: false, max_after: 0))
      }
      let written = write_page(freed, number, interior_page_content(cells, adopt), limits)?
      return Ok(DeleteStep(snapshot: written, removed: true, kind: Content, adopt: 0, max_changed: step.max_changed, max_after: step.max_after))
    }
    Gone => {
      let freed = space.free(step.snapshot, child, limits)?
      if n == 0 {
        return Ok(DeleteStep(snapshot: freed, removed: true, kind: Gone, adopt: 0, max_changed: true, max_after: 0))
      }
      let cells = raw_interior_cells(raw)?
      var updated: List[pagecodec.TableInteriorCell] = []
      var new_right = right
      var page_max_changed = false
      var page_max_after = 0
      if j < n {
        for i in range(n) {
          if i != j {
            updated += [cells[i]]
          }
        }
      } else {
        for i in range(n - 1) {
          updated += [cells[i]]
        }
        new_right = cells[n - 1].left_child
        page_max_changed = true
        page_max_after = cells[n - 1].key
      }
      if updated.len() == 0 {
        return Ok(DeleteStep(snapshot: freed, removed: true, kind: Replace, adopt: new_right, max_changed: page_max_changed and j == n, max_after: page_max_after))
      }
      let written = write_page(freed, number, interior_page_content(updated, new_right), limits)?
      Ok(DeleteStep(snapshot: written, removed: true, kind: Content, adopt: 0, max_changed: page_max_changed and j == n, max_after: page_max_after))
    }
  }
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
      pagecodec.LeafTable => {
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
      pagecodec.InteriorTable => {
        let cells = interior_cells_of(decoded.cells, number)?
        for cell in cells {
          stack += [cell.left_child]
        }
        let right = decoded.right_child ?? 0
        if right <= 0 {
          return Err(failure.DbError.Corrupt(page: number, message: "interior table page has no right child"))
        }
        stack += [right]
      }
      else => return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not a table b-tree page"))
    }
  }
  Ok(pages)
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

proc make_leaf_cell(snapshot: page.Snapshot, rowid: Int, record: Bytes, limits: transaction.Limits) -> Result[CellMade, failure.DbError] {
  let usable = snapshot.format.usable_size
  let payload_size = record.len()
  let local_len = pagecodec.table_leaf_local_length(usable, payload_size)?
  if local_len < payload_size {
    let overflow = write_overflow(snapshot, record[local_len..], limits)?
    let first: Int? = overflow.first
    return Ok(CellMade(snapshot: overflow.snapshot, cell: pagecodec.TableLeafCell(rowid: rowid, payload_size: payload_size, local_payload: record[..local_len], overflow_page: first)))
  }
  let none: Int? = null
  Ok(CellMade(snapshot: snapshot, cell: pagecodec.TableLeafCell(rowid: rowid, payload_size: payload_size, local_payload: record, overflow_page: none)))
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

pure page_content(decoded: pagecodec.BTreePage) -> pagecodec.PageContent {
  pagecodec.PageContent(kind: decoded.kind, cells: decoded.cells, right_child: decoded.right_child)
}

pure leaf_page_content(cells: List[pagecodec.TableLeafCell]) -> pagecodec.PageContent {
  var out: List[pagecodec.Cell] = []
  for cell in cells {
    out += [pagecodec.TableLeaf(cell)]
  }
  pagecodec.PageContent(kind: pagecodec.LeafTable, cells: out, right_child: null)
}

pure interior_page_content(cells: List[pagecodec.TableInteriorCell], right: Int) -> pagecodec.PageContent {
  var out: List[pagecodec.Cell] = []
  for cell in cells {
    out += [pagecodec.TableInterior(cell)]
  }
  pagecodec.PageContent(kind: pagecodec.InteriorTable, cells: out, right_child: right)
}

proc leaf_cells_of(cells: List[pagecodec.Cell], number: Int) -> Result[List[pagecodec.TableLeafCell], failure.DbError] {
  var out: List[pagecodec.TableLeafCell] = []
  for cell in cells {
    match cell {
      pagecodec.TableLeaf(c) => out += [c]
      else => return Err(failure.DbError.Corrupt(page: number, message: "expected a table leaf cell"))
    }
  }
  Ok(out)
}

proc interior_cells_of(cells: List[pagecodec.Cell], number: Int) -> Result[List[pagecodec.TableInteriorCell], failure.DbError] {
  var out: List[pagecodec.TableInteriorCell] = []
  for cell in cells {
    match cell {
      pagecodec.TableInterior(c) => out += [c]
      else => return Err(failure.DbError.Corrupt(page: number, message: "expected a table interior cell"))
    }
  }
  Ok(out)
}

proc check_interior_order(cells: List[pagecodec.TableInteriorCell], number: Int) -> Result[Unit, failure.DbError] {
  var has_prev = false
  var prev = 0
  for cell in cells {
    if has_prev and cell.key <= prev {
      return Err(failure.DbError.Corrupt(page: number, message: "table interior keys are not strictly increasing"))
    }
    prev = cell.key
    has_prev = true
  }
  Ok(())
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

pure leaf_cell_size(cell: pagecodec.TableLeafCell) -> Int {
  var raw = varint_len(cell.payload_size) + varint_len(cell.rowid) + cell.local_payload.len()
  if cell.overflow_page != null {
    raw += 4
  }
  padded_cell_size(raw)
}

pure interior_cell_size(cell: pagecodec.TableInteriorCell) -> Int {
  padded_cell_size(4 + varint_len(cell.key))
}

pure leaf_sizes(cells: List[pagecodec.TableLeafCell]) -> List[Int] {
  var out: List[Int] = []
  for cell in cells {
    out += [leaf_cell_size(cell)]
  }
  out
}

pure interior_sizes(cells: List[pagecodec.TableInteriorCell]) -> List[Int] {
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
  if n < 2 { return -1 }
  var total = 0
  for size in sizes {
    total += size
  }
  var best = -1
  var best_diff = 0
  var prefix = 0
  for k in range(1, n) {
    prefix += sizes[k - 1]
    let left_need = header_offset + 8 + k * 2 + prefix
    let right_need = 8 + (n - k) * 2 + (total - prefix)
    if left_need <= usable and right_need <= usable {
      var diff = left_need - right_need
      if diff < 0 { diff = -diff }
      if best == -1 or diff < best_diff {
        best = k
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
