##! Rowid table B-tree reader. scan yields TableRow values (rowid and raw record payload) in rowid order, forward or backward, optionally starting at a rowid; seek finds one exact rowid. Each page is read once along the current path and stopping a scan early stops further reads. scan validates every page it decodes, rejecting wrong page kinds, depth over 20, path cycles, unsorted keys, duplicate rowids and keys outside parent bounds with Corrupt naming the page; seek binary-searches the visited pages and validates their kind, depth, path cycles and cell rowids. A page read from the database file (not an in-memory overlay page) is untrusted external input: seek validates its whole decoded structure, every leaf cell record and the page rowid order and parent bounds before using it. The record payload is raw: catalog concerns such as INTEGER PRIMARY KEY stored as NULL, columns omitted from short records and REAL values stored as integers are not interpreted here.

use src.contracts.failure
use src.contracts.page as page
use src.storage.codec.page as pagecodec
use src.storage.tree.fast_page
use src.storage.tree.payload
use src.storage.tree.record_fast
use src.storage.tree.source
use src.storage.tree.types as tree

## One rowid table entry: its rowid and raw record payload bytes.
export type TableRow = {rowid: Int, record: Bytes}

type Bounds = {has_lo: Bool, lo: Int, has_hi: Bool, hi: Int}
type Frame = {page_number: Int, data: fast_page.RawPage, next: Int, bounds: Bounds}
type Descent = {stack: List[Frame], remaining: Int}

pure is_forward(direction: tree.Direction) -> Bool {
  match direction {
    tree.Forward => true
    tree.Backward => false
  }
}

pure table_interior_key(cell: pagecodec.Cell, page_number: Int) -> Result[Int, failure.DbError] {
  match cell {
    pagecodec.TableInterior(c) => Ok(c.key)
    else => Err(failure.DbError.Corrupt(page: page_number, message: "expected a table interior cell"))
  }
}

pure leaf_rowid(cell: pagecodec.Cell, page_number: Int) -> Result[Int, failure.DbError] {
  match cell {
    pagecodec.TableLeaf(c) => Ok(c.rowid)
    else => Err(failure.DbError.Corrupt(page: page_number, message: "expected a table leaf cell"))
  }
}

pure leaf_cell(cell: pagecodec.Cell, page_number: Int) -> Result[pagecodec.TableLeafCell, failure.DbError] {
  match cell {
    pagecodec.TableLeaf(c) => Ok(c)
    else => Err(failure.DbError.Corrupt(page: page_number, message: "expected a table leaf cell"))
  }
}

pure validate_page(decoded: pagecodec.BTreePage, page_number: Int, bounds: Bounds) -> Result[Unit, failure.DbError] {
  match decoded.kind {
    pagecodec.LeafTable => {
      var has_prev = false
      var prev = 0
      for cell in decoded.cells {
        let rowid = leaf_rowid(cell, page_number)?
        if has_prev and rowid <= prev {
          return Err(failure.DbError.Corrupt(page: page_number, message: "table leaf rowids are not strictly increasing"))
        }
        if bounds.has_lo and rowid <= bounds.lo {
          return Err(failure.DbError.Corrupt(page: page_number, message: f"rowid {rowid} is below parent lower bound {bounds.lo}"))
        }
        if bounds.has_hi and rowid > bounds.hi {
          return Err(failure.DbError.Corrupt(page: page_number, message: f"rowid {rowid} is above parent upper bound {bounds.hi}"))
        }
        prev = rowid
        has_prev = true
      }
      Ok(())
    }
    pagecodec.InteriorTable => {
      var has_prev = false
      var prev = 0
      for cell in decoded.cells {
        let key = table_interior_key(cell, page_number)?
        if has_prev and key <= prev {
          return Err(failure.DbError.Corrupt(page: page_number, message: "table interior keys are not strictly increasing"))
        }
        if bounds.has_lo and key <= bounds.lo {
          return Err(failure.DbError.Corrupt(page: page_number, message: f"interior key {key} is below parent lower bound {bounds.lo}"))
        }
        if bounds.has_hi and key > bounds.hi {
          return Err(failure.DbError.Corrupt(page: page_number, message: f"interior key {key} is above parent upper bound {bounds.hi}"))
        }
        prev = key
        has_prev = true
      }
      let right = decoded.right_child ?? 0
      if right <= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "interior table page has no right child"))
      }
      Ok(())
    }
    else => Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is not a table b-tree page"))
  }
}

pure scan_corrupt(page_number: Int, message: Str) -> Result[Unit, failure.DbError] {
  Err(failure.DbError.Corrupt(page: page_number, message: message))
}

pure check_scan_rowid(forward: Bool, has_prev: Bool, prev: Int, rowid: Int, bounds: Bounds, page_number: Int) -> Result[Unit, failure.DbError] {
  if has_prev {
    if forward and rowid <= prev {
      return Err(failure.DbError.Corrupt(page: page_number, message: "table leaf rowids are not strictly increasing"))
    }
    if !forward and rowid >= prev {
      return Err(failure.DbError.Corrupt(page: page_number, message: "table leaf rowids are not strictly increasing"))
    }
  }
  if bounds.has_lo and rowid <= bounds.lo {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"rowid {rowid} is below parent lower bound {bounds.lo}"))
  }
  if bounds.has_hi and rowid > bounds.hi {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"rowid {rowid} is above parent upper bound {bounds.hi}"))
  }
  Ok(())
}

proc validate_raw_interior(raw: fast_page.RawPage, page_number: Int, bounds: Bounds) -> Result[Unit, failure.DbError] {
  let n = raw.ncell
  var has_prev = false
  var prev = 0
  var i = 0
  while i < n {
    let cell = fast_page.table_interior_cell(raw, i)?
    let key = cell.key
    if has_prev and key <= prev {
      return Err(failure.DbError.Corrupt(page: page_number, message: "table interior keys are not strictly increasing"))
    }
    if bounds.has_lo and key <= bounds.lo {
      return Err(failure.DbError.Corrupt(page: page_number, message: f"interior key {key} is below parent lower bound {bounds.lo}"))
    }
    if bounds.has_hi and key > bounds.hi {
      return Err(failure.DbError.Corrupt(page: page_number, message: f"interior key {key} is above parent upper bound {bounds.hi}"))
    }
    prev = key
    has_prev = true
    i += 1
  }
  let right = raw.right_child ?? 0
  if right <= 0 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "interior table page has no right child"))
  }
  Ok(())
}

proc child_bounds(frame: Frame, child_index: Int) -> Result[Bounds, failure.DbError] {
  let n = frame.data.ncell
  var has_lo = frame.bounds.has_lo
  var lo = frame.bounds.lo
  var has_hi = frame.bounds.has_hi
  var hi = frame.bounds.hi
  if child_index > 0 {
    let cell = fast_page.table_interior_cell(frame.data, child_index - 1)?
    has_lo = true
    lo = cell.key
  }
  if child_index < n {
    let cell = fast_page.table_interior_cell(frame.data, child_index)?
    has_hi = true
    hi = cell.key
  }
  Ok(Bounds(has_lo: has_lo, lo: lo, has_hi: has_hi, hi: hi))
}

proc child_page(frame: Frame, child_index: Int) -> Result[Int, failure.DbError] {
  let n = frame.data.ncell
  if child_index < n {
    let cell = fast_page.table_interior_cell(frame.data, child_index)?
    Ok(cell.left_child)
  } else {
    let right = frame.data.right_child ?? 0
    if right <= 0 {
      Err(failure.DbError.Corrupt(page: frame.page_number, message: "interior table page has no right child"))
    } else {
      Ok(right)
    }
  }
}

proc choose_child(frame: Frame, direction: tree.Direction, has_start: Bool, start_value: Int) -> Result[Int, failure.DbError] {
  let n = frame.data.ncell
  if !has_start {
    match direction {
      tree.Forward => { return Ok(0) }
      tree.Backward => { return Ok(n) }
    }
  }
  var i = 0
  while i < n {
    let cell = fast_page.table_interior_cell(frame.data, i)?
    if cell.key >= start_value {
      return Ok(i)
    }
    i += 1
  }
  Ok(n)
}

proc initial_cell(raw: fast_page.RawPage, page_number: Int, direction: tree.Direction, has_start: Bool, start_value: Int) -> Result[Int, failure.DbError] {
  let n = raw.ncell
  if is_forward(direction) {
    if !has_start {
      return Ok(0)
    }
    var i = 0
    while i < n {
      let rowid = fast_page.table_leaf_rowid(raw, i)?
      if rowid >= start_value {
        return Ok(i)
      }
      i += 1
    }
    Ok(n)
  } else {
    if !has_start {
      return Ok(n - 1)
    }
    var i = n - 1
    while i >= 0 {
      let rowid = fast_page.table_leaf_rowid(raw, i)?
      if rowid <= start_value {
        return Ok(i)
      }
      i -= 1
    }
    Ok(-1)
  }
}

proc descend_to_leaf(snapshot: page.Snapshot, page_number: Int, bounds: Bounds, direction: tree.Direction, has_start: Bool, start_value: Int, stack_prefix: List[Frame], remaining_in: Int, max_payload: Int) -> Result[Descent, failure.DbError] {
  var stack = stack_prefix
  var current = page_number
  var current_bounds = bounds
  var remaining = remaining_in
  loop {
    for frame in stack {
      if frame.page_number == current {
        return Err(failure.DbError.Corrupt(page: current, message: f"table tree path revisits page {current}"))
      }
    }
    let depth = stack.len() + 1
    if depth > tree.max_depth() {
      return Err(failure.DbError.Corrupt(page: current, message: f"table tree depth {depth} exceeds {tree.max_depth()}"))
    }
    if remaining <= 0 {
      return Err(failure.DbError.Corrupt(page: current, message: "table page visits exceed the snapshot page count"))
    }
    remaining -= 1
    let raw = fast_page.read(snapshot, current)?
    if !raw.internal {
      validate_external_scan_page(snapshot, current, raw, current_bounds)?
    } else {
      match raw.kind {
        pagecodec.LeafTable => {},
        pagecodec.InteriorTable => validate_raw_interior(raw, current, current_bounds)?,
        else => return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not a table b-tree page")),
      }
    }
    let leaf = match raw.kind {
      pagecodec.LeafTable => true,
      else => false,
    }
    if leaf {
      let first_cell = initial_cell(raw, current, direction, has_start, start_value)?
      stack += [Frame(page_number: current, data: raw, next: first_cell, bounds: current_bounds)]
      return Ok(Descent(stack: stack, remaining: remaining))
    }
    let frame = Frame(page_number: current, data: raw, next: 0, bounds: current_bounds)
    let child_index = choose_child(frame, direction, has_start, start_value)?
    let next_child = if is_forward(direction) { child_index + 1 } else { child_index - 1 }
    let advanced = Frame(page_number: current, data: raw, next: next_child, bounds: current_bounds)
    let bounds_next = child_bounds(frame, child_index)?
    let child = child_page(frame, child_index)?
    stack += [advanced]
    current = child
    current_bounds = bounds_next
  }
}

proc validate_external_scan_page(snapshot: page.Snapshot, number: Int, raw: fast_page.RawPage, bounds: Bounds) -> Result[Unit, failure.DbError] {
  let decoded = pagecodec.decode(raw.image, number, snapshot.format.usable_size)?
  validate_page(decoded, number, bounds)
}

proc validate_external_table_page(snapshot: page.Snapshot, number: Int, raw: fast_page.RawPage, bounds: Bounds, max_payload: Int) -> Result[Unit, failure.DbError] {
  let decoded = pagecodec.decode(raw.image, number, snapshot.format.usable_size)?
  validate_page(decoded, number, bounds)?
  match decoded.kind {
    pagecodec.LeafTable => {
      for cell in decoded.cells {
        let c = leaf_cell(cell, number)?
        let record = payload.assemble_payload(snapshot, number, c.payload_size, c.local_payload, c.overflow_page, max_payload)?
        match record_fast.decode(record) {
          Ok(_) => {},
          Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: number, message: message)) },
          Err(other) => { return Err(other) },
        }
      }
    },
    else => {},
  }
  Ok(())
}

## Yields rowid and raw record payload in rowid order; Forward starts at the first rowid >= start or the first row when start is null, Backward starts at the first rowid <= start or the last row when start is null.
export stream scan(snapshot: page.Snapshot, root: Int, direction: tree.Direction, start: Int?, max_payload: Int) -> Stream[TableRow] {
  let has_start = start != null
  let start_value = start ?? 0
  let root_bounds = Bounds(has_lo: false, lo: 0, has_hi: false, hi: 0)
  let first = descend_to_leaf(snapshot, root, root_bounds, direction, has_start, start_value, [], snapshot.page_count, max_payload)?
  var stack = first.stack
  var remaining = first.remaining
  let forward = is_forward(direction)
  while stack.len() > 0 {
    let top = stack[stack.len() - 1]
    let leaf = match top.data.kind {
      pagecodec.LeafTable => true,
      else => false,
    }
    if leaf {
      let count = top.data.ncell
      let page_number = top.page_number
      let raw_page = top.data
      let bounds = top.bounds
      var cell_index = top.next
      var has_prev = false
      var prev = 0
      if forward {
        let usable = raw_page.usable_size
        let image = raw_page.image
        let has_offsets = raw_page.has_offsets
        let offsets = raw_page.offsets
        let ptr_start = raw_page.ptr_start
        let has_lo = bounds.has_lo
        let has_hi = bounds.has_hi
        let lo = bounds.lo
        let hi = bounds.hi
        while cell_index < count {
          let off = if has_offsets {
            offsets[cell_index]
          } else {
            let at_ptr = ptr_start + cell_index * 2
            (image.byte_at(at_ptr) ?? 0) * 256 + (image.byte_at(at_ptr + 1) ?? 0)
          }
          var rowid = 0
          var record = b""
          var fast_ok = false
          if off >= 0 and off < usable {
            let b0 = image.byte_at(off) ?? 0
            if b0 < 128 {
              let at = off + 1
              if at < usable {
                let r0 = image.byte_at(at) ?? 0
                var body_start = 0
                var row_ok = true
                if r0 < 128 {
                  rowid = r0
                  body_start = at + 1
                } else if at + 1 < usable and (image.byte_at(at + 1) ?? 0) < 128 {
                  rowid = r0.word_and(127).word_shl(7).word_or(image.byte_at(at + 1) ?? 0)
                  body_start = at + 2
                } else {
                  row_ok = false
                }
                if row_ok and b0 <= usable - 35 and body_start <= usable - b0 {
                  record = image[body_start..body_start + b0]
                  fast_ok = true
                }
              }
            }
          }
          if !fast_ok {
            let cell = fast_page.table_leaf_cell(raw_page, cell_index)?
            rowid = cell.rowid
            record = if cell.overflow_page == null and cell.local_payload.len() == cell.payload_size and cell.payload_size <= max_payload {
              cell.local_payload
            } else {
              payload.assemble_payload(snapshot, page_number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?
            }
          }
          if has_prev and rowid <= prev {
            scan_corrupt(page_number, "table leaf rowids are not strictly increasing")?
          }
          if has_lo and rowid <= lo {
            scan_corrupt(page_number, f"rowid {rowid} is below parent lower bound {lo}")?
          }
          if has_hi and rowid > hi {
            scan_corrupt(page_number, f"rowid {rowid} is above parent upper bound {hi}")?
          }
          prev = rowid
          has_prev = true
          yield TableRow(rowid: rowid, record: record)
          cell_index += 1
        }
      } else {
        let usable = raw_page.usable_size
        let image = raw_page.image
        let has_offsets = raw_page.has_offsets
        let offsets = raw_page.offsets
        let ptr_start = raw_page.ptr_start
        let has_lo = bounds.has_lo
        let has_hi = bounds.has_hi
        let lo = bounds.lo
        let hi = bounds.hi
        while cell_index >= 0 {
          let off = if has_offsets {
            offsets[cell_index]
          } else {
            let at_ptr = ptr_start + cell_index * 2
            (image.byte_at(at_ptr) ?? 0) * 256 + (image.byte_at(at_ptr + 1) ?? 0)
          }
          var rowid = 0
          var record = b""
          var fast_ok = false
          if off >= 0 and off < usable {
            let b0 = image.byte_at(off) ?? 0
            if b0 < 128 {
              let at = off + 1
              if at < usable {
                let r0 = image.byte_at(at) ?? 0
                var body_start = 0
                var row_ok = true
                if r0 < 128 {
                  rowid = r0
                  body_start = at + 1
                } else if at + 1 < usable and (image.byte_at(at + 1) ?? 0) < 128 {
                  rowid = r0.word_and(127).word_shl(7).word_or(image.byte_at(at + 1) ?? 0)
                  body_start = at + 2
                } else {
                  row_ok = false
                }
                if row_ok and b0 <= usable - 35 and body_start <= usable - b0 {
                  record = image[body_start..body_start + b0]
                  fast_ok = true
                }
              }
            }
          }
          if !fast_ok {
            let cell = fast_page.table_leaf_cell(raw_page, cell_index)?
            rowid = cell.rowid
            record = if cell.overflow_page == null and cell.local_payload.len() == cell.payload_size and cell.payload_size <= max_payload {
              cell.local_payload
            } else {
              payload.assemble_payload(snapshot, page_number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?
            }
          }
          if has_prev and rowid >= prev {
            scan_corrupt(page_number, "table leaf rowids are not strictly increasing")?
          }
          if has_lo and rowid <= lo {
            scan_corrupt(page_number, f"rowid {rowid} is below parent lower bound {lo}")?
          }
          if has_hi and rowid > hi {
            scan_corrupt(page_number, f"rowid {rowid} is above parent upper bound {hi}")?
          }
          prev = rowid
          has_prev = true
          yield TableRow(rowid: rowid, record: record)
          cell_index -= 1
        }
      }
      stack = stack[..stack.len() - 1]
    } else {
      let count = top.data.ncell
      var has_child = false
      var child_index = 0
      if forward {
        if top.next <= count {
          has_child = true
          child_index = top.next
        }
      } else {
        if top.next >= 0 {
          has_child = true
          child_index = top.next
        }
      }
      if !has_child {
        stack = stack[..stack.len() - 1]
      } else {
        let next_child = if forward { child_index + 1 } else { child_index - 1 }
        let advanced = Frame(page_number: top.page_number, data: top.data, next: next_child, bounds: top.bounds)
        let bounds_next = child_bounds(top, child_index)?
        let child = child_page(top, child_index)?
        var prefix = stack[..stack.len() - 1]
        prefix += [advanced]
        let descended = descend_to_leaf(snapshot, child, bounds_next, direction, false, 0, prefix, remaining, max_payload)?
        stack = descended.stack
        remaining = descended.remaining
      }
    }
  }
}

## Returns the row with exactly rowid, or null when absent, reading the root-to-leaf path and decoding only the cells its binary search visits on trusted internal pages; a page read from the database file is validated over its whole image, every leaf cell record and its rowid order and parent bounds before use.
export proc seek(snapshot: page.Snapshot, root: Int, rowid: Int, max_payload: Int) -> Result[TableRow?, failure.DbError] {
  var path: List[Int] = []
  var current = root
  var bounds = Bounds(has_lo: false, lo: 0, has_hi: false, hi: 0)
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
    let raw = fast_page.read(snapshot, current)?
    let count = raw.ncell
    if !raw.internal {
      validate_external_table_page(snapshot, current, raw, bounds, max_payload)?
    }
    match raw.kind {
      pagecodec.LeafTable => {
        var lo = 0
        var hi = count
        while lo < hi {
          let mid = (lo + hi) / 2
          let candidate = fast_page.table_leaf_rowid(raw, mid)?
          if candidate < rowid { lo = mid + 1 } else { hi = mid }
        }
        if lo < count {
          let cell = fast_page.table_leaf_cell(raw, lo)?
          if cell.rowid == rowid {
            let record = payload.assemble_payload(snapshot, current, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?
            let found: TableRow? = TableRow(rowid: cell.rowid, record: record)
            return Ok(found)
          }
        }
        let absent: TableRow? = null
        return Ok(absent)
      },
      pagecodec.InteriorTable => {
        var lo = 0
        var hi = count
        while lo < hi {
          let mid = (lo + hi) / 2
          let cell = fast_page.table_interior_cell(raw, mid)?
          if cell.key < rowid { lo = mid + 1 } else { hi = mid }
        }
        var child = raw.right_child ?? 0
        if lo < count {
          let cell = fast_page.table_interior_cell(raw, lo)?
          child = cell.left_child
        } else if child <= 0 {
          return Err(failure.DbError.Corrupt(page: current, message: "interior table page has no right child"))
        }
        var next_has_lo = bounds.has_lo
        var next_lo = bounds.lo
        var next_has_hi = bounds.has_hi
        var next_hi = bounds.hi
        if lo > 0 {
          let previous = fast_page.table_interior_cell(raw, lo - 1)?
          next_has_lo = true
          next_lo = previous.key
        }
        if lo < count {
          let following = fast_page.table_interior_cell(raw, lo)?
          next_has_hi = true
          next_hi = following.key
        }
        bounds = Bounds(has_lo: next_has_lo, lo: next_lo, has_hi: next_has_hi, hi: next_hi)
        path += [current]
        current = child
      },
      else => {
        return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not a table b-tree page"))
      },
    }
  }
}
