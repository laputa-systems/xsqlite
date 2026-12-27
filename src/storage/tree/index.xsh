##! Index B-tree reader for ordinary indexes and WITHOUT ROWID tables. scan yields decoded key records in index order, forward or backward, including entries stored in interior cells because those are real entries. seek returns the first entry at or after a key prefix using ordering.compare_index with the caller's KeyPart list, honoring DESC and collations; the KeyPart list must cover the complete ordering including tie-breakers such as the rowid appended to an index record. scan validates every page it decodes, rejecting wrong page kinds, depth over 20, path cycles, records shorter than the key parts, unsorted or duplicate keys and keys outside exclusive parent bounds with Corrupt naming the page; seek binary-searches the visited pages and validates their kind, depth, path cycles and the records it compares. Records are returned raw; catalog concerns such as column mapping, omitted columns and REAL storage are not interpreted here.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.value
use src.storage.codec.ordering
use src.storage.codec.page as pagecodec
use src.storage.tree.fast_page
use src.storage.tree.payload
use src.storage.tree.record_fast
use src.storage.tree.source
use src.storage.tree.types as tree

## One decoded index key record.
export type KeyRecord = {values: List[value.Value]}

type KeyBounds = {has_lo: Bool, lo: List[value.Value], has_hi: Bool, hi: List[value.Value]}
type Frame = {page_number: Int, data: pagecodec.BTreePage, records: List[List[value.Value]], next: Int, bounds: KeyBounds}
type Descent = {stack: List[Frame], remaining: Int}
type SeekFrame = {page_number: Int, has_candidate: Bool, candidate: List[value.Value]}
type FastSeekFrame = {page_number: Int, raw: fast_page.RawPage, next: Int, bounds: KeyBounds, records: List[List[value.Value]]?}
type FastDescent = {stack: List[FastSeekFrame], remaining: Int}

pure no_values() -> List[value.Value] {
  []
}

pure is_forward(direction: tree.Direction) -> Bool {
  match direction {
    tree.Forward => true
    tree.Backward => false
  }
}

pure root_bounds() -> KeyBounds {
  KeyBounds(has_lo: false, lo: no_values(), has_hi: false, hi: no_values())
}

pure compare_full(left: List[value.Value], right: List[value.Value], keys: List[ordering.KeyPart], page_number: Int) -> Result[Int, failure.DbError] {
  if left.len() < keys.len() or right.len() < keys.len() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {left.len()} values, fewer than {keys.len()} key parts"))
  }
  match ordering.compare_index(left, right, keys, keys.len()) {
    Ok(order) => Ok(order)
    Err(_) => Err(failure.DbError.Corrupt(page: page_number, message: "index records do not match the key parts"))
  }
}

pure compare_prefix(record: List[value.Value], target: List[value.Value], keys: List[ordering.KeyPart], page_number: Int) -> Result[Int, failure.DbError] {
  if target.len() > keys.len() {
    return Err(failure.DbError.Mismatch(message: f"key prefix length {target.len()} exceeds {keys.len()} key parts"))
  }
  if record.len() < keys.len() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {record.len()} values, fewer than {keys.len()} key parts"))
  }
  match ordering.compare_index(record, target, keys, target.len()) {
    Ok(order) => Ok(order)
    Err(_) => Err(failure.DbError.Corrupt(page: page_number, message: "index record does not match the key prefix"))
  }
}

proc decode_cell_record(snapshot: page.Snapshot, page_number: Int, payload_size: Int, local_payload: Bytes, overflow_page: Int?, max_payload: Int) -> Result[List[value.Value], failure.DbError] {
  let full = payload.assemble_payload(snapshot, page_number, payload_size, local_payload, overflow_page, max_payload)?
  match record_fast.decode(full) {
    Ok(values) => Ok(values)
    Err(failure.DbError.Corrupt {message, ..}) => Err(failure.DbError.Corrupt(page: page_number, message: message))
    Err(other) => Err(other)
  }
}

proc decode_cell_prefix(snapshot: page.Snapshot, page_number: Int, payload_size: Int, local_payload: Bytes, overflow_page: Int?, max_payload: Int, count: Int) -> Result[List[value.Value], failure.DbError] {
  let full = payload.assemble_payload(snapshot, page_number, payload_size, local_payload, overflow_page, max_payload)?
  match record_fast.decode_prefix(full, count) {
    Ok(values) => Ok(values)
    Err(failure.DbError.Corrupt {message, ..}) => Err(failure.DbError.Corrupt(page: page_number, message: message))
    Err(other) => Err(other)
  }
}

pure validate_sequence(records: List[List[value.Value]], keys: List[ordering.KeyPart], bounds: KeyBounds, page_number: Int) -> Result[Unit, failure.DbError] {
  for i in range(records.len()) {
    if records[i].len() < keys.len() {
      return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {records[i].len()} values, fewer than {keys.len()} key parts"))
    }
    if i > 0 {
      let order = compare_full(records[i - 1], records[i], keys, page_number)?
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are not strictly increasing"))
      }
    }
  }
  if records.len() > 0 {
    if bounds.has_lo {
      let order = compare_full(records[0], bounds.lo, keys, page_number)?
      if order <= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are at or below the parent lower bound"))
      }
    }
    if bounds.has_hi {
      let order = compare_full(records[records.len() - 1], bounds.hi, keys, page_number)?
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are at or above the parent upper bound"))
      }
    }
  }
  Ok(())
}

proc decode_page_records(snapshot: page.Snapshot, decoded: pagecodec.BTreePage, page_number: Int, keys: List[ordering.KeyPart], bounds: KeyBounds, max_payload: Int) -> Result[List[List[value.Value]], failure.DbError] {
  var records: List[List[value.Value]] = []
  match decoded.kind {
    pagecodec.LeafIndex => {
      for cell in decoded.cells {
        match cell {
          pagecodec.IndexLeaf(c) => {
            let record = decode_cell_record(snapshot, page_number, c.payload_size, c.local_payload, c.overflow_page, max_payload)?
            records += [record]
          }
          else => { return Err(failure.DbError.Corrupt(page: page_number, message: "non-index-leaf cell on a leaf index page")) }
        }
      }
    }
    pagecodec.InteriorIndex => {
      for cell in decoded.cells {
        match cell {
          pagecodec.IndexInterior(c) => {
            let record = decode_cell_record(snapshot, page_number, c.payload_size, c.local_payload, c.overflow_page, max_payload)?
            records += [record]
          }
          else => { return Err(failure.DbError.Corrupt(page: page_number, message: "non-index-interior cell on an interior index page")) }
        }
      }
      let right = decoded.right_child ?? 0
      if right <= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "interior index page has no right child"))
      }
    }
    else => { return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is not an index b-tree page")) }
  }
  validate_sequence(records, keys, bounds, page_number)?
  Ok(records)
}

pure child_bounds(frame: Frame, child_index: Int) -> KeyBounds {
  let count = frame.records.len()
  var has_lo = frame.bounds.has_lo
  var lo = frame.bounds.lo
  var has_hi = frame.bounds.has_hi
  var hi = frame.bounds.hi
  if child_index > 0 {
    has_lo = true
    lo = frame.records[child_index - 1]
  }
  if child_index < count {
    has_hi = true
    hi = frame.records[child_index]
  }
  KeyBounds(has_lo: has_lo, lo: lo, has_hi: has_hi, hi: hi)
}

pure child_page(frame: Frame, child_index: Int) -> Result[Int, failure.DbError] {
  let count = frame.records.len()
  if child_index < count {
    match frame.data.cells[child_index] {
      pagecodec.IndexInterior(c) => Ok(c.left_child)
      else => Err(failure.DbError.Corrupt(page: frame.page_number, message: "non-index-interior cell on an interior index page"))
    }
  } else {
    let right = frame.data.right_child ?? 0
    if right <= 0 {
      Err(failure.DbError.Corrupt(page: frame.page_number, message: "interior index page has no right child"))
    } else {
      Ok(right)
    }
  }
}

proc descend_leftmost(snapshot: page.Snapshot, root: Int, bounds: KeyBounds, keys: List[ordering.KeyPart], direction: tree.Direction, max_payload: Int, stack_prefix: List[Frame], remaining_in: Int) -> Result[Descent, failure.DbError] {
  var stack = stack_prefix
  var current = root
  var current_bounds = bounds
  var remaining = remaining_in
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
    if remaining <= 0 {
      return Err(failure.DbError.Corrupt(page: current, message: "index page visits exceed the snapshot page count"))
    }
    remaining -= 1
    let image = source.read_page(snapshot, current)?
    let decoded = pagecodec.decode(image, current, snapshot.format.usable_size)?
    let records = decode_page_records(snapshot, decoded, current, keys, current_bounds, max_payload)?
    let leaf = match decoded.kind {
      pagecodec.LeafIndex => true
      else => false
    }
    if leaf {
      let next = if is_forward(direction) { 0 } else { records.len() - 1 }
      stack += [Frame(page_number: current, data: decoded, records: records, next: next, bounds: current_bounds)]
      return Ok(Descent(stack: stack, remaining: remaining))
    }
    let frame = Frame(page_number: current, data: decoded, records: records, next: 0, bounds: current_bounds)
    let count = records.len()
    let child_index = if is_forward(direction) { 0 } else { count }
    let bounds_next = child_bounds(frame, child_index)
    let child = child_page(frame, child_index)?
    let advanced = Frame(page_number: current, data: decoded, records: records, next: 1, bounds: current_bounds)
    stack += [advanced]
    current = child
    current_bounds = bounds_next
  }
}

proc leaf_prefix_at(snapshot: page.Snapshot, page_number: Int, raw: fast_page.RawPage, index: Int, keys: List[ordering.KeyPart], max_payload: Int) -> Result[List[value.Value], failure.DbError] {
  let cell = fast_page.index_leaf_cell(raw, index)?
  decode_cell_prefix(snapshot, page_number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload, keys.len())
}

proc interior_prefix_at(snapshot: page.Snapshot, page_number: Int, raw: fast_page.RawPage, index: Int, keys: List[ordering.KeyPart], max_payload: Int) -> Result[List[value.Value], failure.DbError] {
  let cell = fast_page.index_interior_cell(raw, index)?
  decode_cell_prefix(snapshot, page_number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload, keys.len())
}

proc external_index_records(snapshot: page.Snapshot, number: Int, raw: fast_page.RawPage, keys: List[ordering.KeyPart], bounds: KeyBounds, max_payload: Int) -> Result[List[List[value.Value]], failure.DbError] {
  var records: List[List[value.Value]] = []
  match raw.kind {
    pagecodec.LeafIndex => {
      for i in range(raw.offsets.len()) {
        let cell = fast_page.index_leaf_cell(raw, i)?
        records += [decode_cell_record(snapshot, number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?]
      }
    },
    pagecodec.InteriorIndex => {
      for i in range(raw.offsets.len()) {
        let cell = fast_page.index_interior_cell(raw, i)?
        records += [decode_cell_record(snapshot, number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?]
      }
    },
    else => return Err(failure.DbError.Corrupt(page: number, message: f"page {number} is not an index b-tree page")),
  }
  validate_sequence(records, keys, bounds, number)?
  Ok(records)
}

pure child_bounds_from_records(bounds: KeyBounds, records: List[List[value.Value]], child_index: Int) -> KeyBounds {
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
  KeyBounds(has_lo: has_lo, lo: lo, has_hi: has_hi, hi: hi)
}

proc interior_bounds_at(snapshot: page.Snapshot, number: Int, raw: fast_page.RawPage, bounds: KeyBounds, records: List[List[value.Value]]?, child_index: Int, max_payload: Int) -> Result[KeyBounds, failure.DbError] {
  if records != null {
    let in_hand: List[List[value.Value]] = records ?? []
    return Ok(child_bounds_from_records(bounds, in_hand, child_index))
  }
  let count = raw.offsets.len()
  var has_lo = bounds.has_lo
  var lo = bounds.lo
  var has_hi = bounds.has_hi
  var hi = bounds.hi
  if child_index > 0 {
    let cell = fast_page.index_interior_cell(raw, child_index - 1)?
    lo = decode_cell_record(snapshot, number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?
    has_lo = true
  }
  if child_index < count {
    let cell = fast_page.index_interior_cell(raw, child_index)?
    hi = decode_cell_record(snapshot, number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?
    has_hi = true
  }
  Ok(KeyBounds(has_lo: has_lo, lo: lo, has_hi: has_hi, hi: hi))
}

proc descend_forward_target(snapshot: page.Snapshot, root: Int, keys: List[ordering.KeyPart], target: List[value.Value], max_payload: Int, stack_prefix: List[FastSeekFrame], remaining_in: Int) -> Result[FastDescent, failure.DbError] {
  var stack = stack_prefix
  var current = root
  var current_bounds = root_bounds()
  var remaining = remaining_in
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
    if remaining <= 0 {
      return Err(failure.DbError.Corrupt(page: current, message: "index page visits exceed the snapshot page count"))
    }
    remaining -= 1
    let raw = fast_page.read(snapshot, current)?
    let count = raw.offsets.len()
    var validated: List[List[value.Value]]? = null
    if !raw.internal {
      validated = external_index_records(snapshot, current, raw, keys, current_bounds, max_payload)?
    }
    match raw.kind {
      pagecodec.LeafIndex => {
        var lo = 0
        var hi = count
        while lo < hi {
          let mid = (lo + hi) / 2
          var record: List[value.Value] = []
          if validated != null {
            let in_hand: List[List[value.Value]] = validated ?? []
            record = in_hand[mid]
          } else {
            record = leaf_prefix_at(snapshot, current, raw, mid, keys, max_payload)?
          }
          let order = compare_prefix(record, target, keys, current)?
          if order < 0 { lo = mid + 1 } else { hi = mid }
        }
        stack += [FastSeekFrame(page_number: current, raw: raw, next: lo, bounds: current_bounds, records: validated)]
        return Ok(FastDescent(stack: stack, remaining: remaining))
      },
      pagecodec.InteriorIndex => {
        var lo = 0
        var hi = count
        while lo < hi {
          let mid = (lo + hi) / 2
          var record: List[value.Value] = []
          if validated != null {
            let in_hand: List[List[value.Value]] = validated ?? []
            record = in_hand[mid]
          } else {
            record = interior_prefix_at(snapshot, current, raw, mid, keys, max_payload)?
          }
          let order = compare_prefix(record, target, keys, current)?
          if order < 0 { lo = mid + 1 } else { hi = mid }
        }
        let chosen = lo
        let right = raw.right_child ?? 0
        var child = right
        if chosen < count {
          let cell = fast_page.index_interior_cell(raw, chosen)?
          child = cell.left_child
        } else if right <= 0 {
          return Err(failure.DbError.Corrupt(page: current, message: "interior index page has no right child"))
        }
        let next_bounds = interior_bounds_at(snapshot, current, raw, current_bounds, validated, chosen, max_payload)?
        stack += [FastSeekFrame(page_number: current, raw: raw, next: 2 * chosen + 1, bounds: current_bounds, records: validated)]
        current = child
        current_bounds = next_bounds
      },
      else => {
        return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not an index b-tree page"))
      },
    }
  }
}

proc descend_leftmost_fast(snapshot: page.Snapshot, root: Int, bounds: KeyBounds, keys: List[ordering.KeyPart], max_payload: Int, stack_prefix: List[FastSeekFrame], remaining_in: Int) -> Result[FastDescent, failure.DbError] {
  var stack = stack_prefix
  var current = root
  var current_bounds = bounds
  var remaining = remaining_in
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
    if remaining <= 0 {
      return Err(failure.DbError.Corrupt(page: current, message: "index page visits exceed the snapshot page count"))
    }
    remaining -= 1
    let raw = fast_page.read(snapshot, current)?
    var validated: List[List[value.Value]]? = null
    if !raw.internal {
      validated = external_index_records(snapshot, current, raw, keys, current_bounds, max_payload)?
    }
    match raw.kind {
      pagecodec.LeafIndex => {
        stack += [FastSeekFrame(page_number: current, raw: raw, next: 0, bounds: current_bounds, records: validated)]
        return Ok(FastDescent(stack: stack, remaining: remaining))
      },
      pagecodec.InteriorIndex => {
        let count = raw.offsets.len()
        let right = raw.right_child ?? 0
        var child = right
        if count > 0 {
          let cell = fast_page.index_interior_cell(raw, 0)?
          child = cell.left_child
        } else if right <= 0 {
          return Err(failure.DbError.Corrupt(page: current, message: "interior index page has no right child"))
        }
        let next_bounds = interior_bounds_at(snapshot, current, raw, current_bounds, validated, 0, max_payload)?
        stack += [FastSeekFrame(page_number: current, raw: raw, next: 1, bounds: current_bounds, records: validated)]
        current = child
        current_bounds = next_bounds
      },
      else => {
        return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not an index b-tree page"))
      },
    }
  }
}

pure check_seek_target(target: List[value.Value], keys: List[ordering.KeyPart]) -> Result[Unit, failure.DbError] {
  if target.len() > keys.len() {
    return Err(failure.DbError.Mismatch(message: f"key prefix length {target.len()} exceeds {keys.len()} key parts"))
  }
  Ok()
}

proc short_record_error(page_number: Int, count: Int, key_count: Int) -> Result[Unit, failure.DbError] {
  Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {count} values, fewer than {key_count} key parts"))
}

proc require_stream_child(child: Int, page_number: Int) -> Result[Int, failure.DbError] {
  if child <= 0 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "interior index page has no right child"))
  }
  Ok(child)
}

proc stream_page_error(page_number: Int) -> Result[Unit, failure.DbError] {
  Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is not an index b-tree page"))
}

## Yields decoded index records in index order starting at the first entry whose prefix compares at or after target, continuing to the end. Like seek, it reads page headers lazily and decodes only the cells its probes compare or it yields on trusted internal pages; a page read from the database file is validated over its whole image, every cell record and key order and parent bounds before use, validating page kinds, depth, path cycles and record key-prefix lengths with Corrupt naming the page.
export stream seek_scan(snapshot: page.Snapshot, root: Int, keys: List[ordering.KeyPart], target: List[value.Value], max_payload: Int) -> Stream[KeyRecord] {
  let _ = check_seek_target(target, keys)?
  let first = descend_forward_target(snapshot, root, keys, target, max_payload, [], snapshot.page_count)?
  var stack = first.stack
  var remaining = first.remaining
  while stack.len() > 0 {
    let top = stack[stack.len() - 1]
    match top.raw.kind {
      pagecodec.LeafIndex => {
        let count = top.raw.offsets.len()
        if top.next >= count {
          stack = stack[..stack.len() - 1]
        } else {
          var record: List[value.Value] = []
          if top.records != null {
            let in_hand: List[List[value.Value]] = top.records ?? []
            record = in_hand[top.next]
          } else {
            let cell = fast_page.index_leaf_cell(top.raw, top.next)?
            record = decode_cell_record(snapshot, top.page_number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?
            if record.len() < keys.len() {
              short_record_error(top.page_number, record.len(), keys.len())?
            }
          }
          let next_frame = FastSeekFrame(page_number: top.page_number, raw: top.raw, next: top.next + 1, bounds: top.bounds, records: top.records)
          stack = stack[..stack.len() - 1]
          stack += [next_frame]
          yield KeyRecord(values: record)
        }
      },
      pagecodec.InteriorIndex => {
        let count = top.raw.offsets.len()
        let phase = top.next
        if phase > 2 * count {
          stack = stack[..stack.len() - 1]
        } else if phase % 2 == 1 {
          let key_index = (phase - 1) / 2
          var record: List[value.Value] = []
          if top.records != null {
            let in_hand: List[List[value.Value]] = top.records ?? []
            record = in_hand[key_index]
          } else {
            let cell = fast_page.index_interior_cell(top.raw, key_index)?
            record = decode_cell_record(snapshot, top.page_number, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?
            if record.len() < keys.len() {
              short_record_error(top.page_number, record.len(), keys.len())?
            }
          }
          let next_frame = FastSeekFrame(page_number: top.page_number, raw: top.raw, next: phase + 1, bounds: top.bounds, records: top.records)
          stack = stack[..stack.len() - 1]
          stack += [next_frame]
          yield KeyRecord(values: record)
        } else {
          let child_index = phase / 2
          var child = top.raw.right_child ?? 0
          if child_index < count {
            let cell = fast_page.index_interior_cell(top.raw, child_index)?
            child = cell.left_child
          } else {
            child = require_stream_child(child, top.page_number)?
          }
          let next_bounds = interior_bounds_at(snapshot, top.page_number, top.raw, top.bounds, top.records, child_index, max_payload)?
          let advanced = FastSeekFrame(page_number: top.page_number, raw: top.raw, next: phase + 1, bounds: top.bounds, records: top.records)
          var prefix: List[FastSeekFrame] = stack[..stack.len() - 1]
          prefix += [advanced]
          let descended = descend_leftmost_fast(snapshot, child, next_bounds, keys, max_payload, prefix, remaining)?
          stack = descended.stack
          remaining = descended.remaining
        }
      },
      else => {
        stream_page_error(top.page_number)?
      },
    }
  }
}

## Yields decoded index records in index order, forward or backward, including keys stored in interior cells; each page is decoded and validated when first reached.
export stream scan(snapshot: page.Snapshot, root: Int, keys: List[ordering.KeyPart], direction: tree.Direction, max_payload: Int) -> Stream[KeyRecord] {
  let first = descend_leftmost(snapshot, root, root_bounds(), keys, direction, max_payload, [], snapshot.page_count)?
  var stack = first.stack
  var remaining = first.remaining
  while stack.len() > 0 {
    let top = stack[stack.len() - 1]
    let leaf = match top.data.kind {
      pagecodec.LeafIndex => true
      else => false
    }
    if leaf {
      let count = top.records.len()
      var has_cell = false
      var cell_index = 0
      if is_forward(direction) {
        if top.next < count {
          has_cell = true
          cell_index = top.next
        }
      } else {
        if top.next >= 0 {
          has_cell = true
          cell_index = top.next
        }
      }
      if !has_cell {
        stack = stack[..stack.len() - 1]
      } else {
        let record = top.records[cell_index]
        let next_index = if is_forward(direction) { cell_index + 1 } else { cell_index - 1 }
        stack = stack[..stack.len() - 1]
        stack += [Frame(page_number: top.page_number, data: top.data, records: top.records, next: next_index, bounds: top.bounds)]
        yield KeyRecord(values: record)
      }
    } else {
      let count = top.records.len()
      let phase = top.next
      if phase > 2 * count {
        stack = stack[..stack.len() - 1]
      } else if phase % 2 == 1 {
        let key_index = if is_forward(direction) { (phase - 1) / 2 } else { count - 1 - (phase - 1) / 2 }
        let record = top.records[key_index]
        stack = stack[..stack.len() - 1]
        stack += [Frame(page_number: top.page_number, data: top.data, records: top.records, next: phase + 1, bounds: top.bounds)]
        yield KeyRecord(values: record)
      } else {
        let child_index = if is_forward(direction) { phase / 2 } else { count - phase / 2 }
        let bounds_next = child_bounds(top, child_index)
        let child = child_page(top, child_index)?
        let advanced = Frame(page_number: top.page_number, data: top.data, records: top.records, next: phase + 1, bounds: top.bounds)
        var prefix = stack[..stack.len() - 1]
        prefix += [advanced]
        let descended = descend_leftmost(snapshot, child, bounds_next, keys, direction, max_payload, prefix, remaining)?
        stack = descended.stack
        remaining = descended.remaining
      }
    }
  }
}

pure ascend_candidate(stack: List[SeekFrame]) -> KeyRecord? {
  var pending = stack
  while pending.len() > 0 {
    let top = pending[pending.len() - 1]
    pending = pending[..pending.len() - 1]
    if top.has_candidate {
      let found: KeyRecord? = KeyRecord(values: top.candidate)
      return found
    }
  }
  let absent: KeyRecord? = null
  absent
}

## Returns the first index entry whose prefix at target.len() compares at or after target with ordering.compare_index, or null when none exists. On trusted internal pages the descent reads page headers and decodes only the cells its binary search visits; a page read from the database file is validated over its whole image, every cell record and key order and parent bounds before use.
export proc seek(snapshot: page.Snapshot, root: Int, keys: List[ordering.KeyPart], target: List[value.Value], max_payload: Int) -> Result[KeyRecord?, failure.DbError] {
  if target.len() > keys.len() {
    return Err(failure.DbError.Mismatch(message: f"key prefix length {target.len()} exceeds {keys.len()} key parts"))
  }
  var stack: List[SeekFrame] = []
  var current = root
  var current_bounds = root_bounds()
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
    let raw = fast_page.read(snapshot, current)?
    let count = raw.offsets.len()
    var validated: List[List[value.Value]]? = null
    if !raw.internal {
      validated = external_index_records(snapshot, current, raw, keys, current_bounds, max_payload)?
    }
    match raw.kind {
      pagecodec.LeafIndex => {
        if validated != null {
          let in_hand: List[List[value.Value]] = validated ?? []
          for record in in_hand {
            let order = compare_prefix(record, target, keys, current)?
            if order >= 0 {
              let result: KeyRecord? = KeyRecord(values: record)
              return Ok(result)
            }
          }
          return Ok(ascend_candidate(stack))
        }
        var lo = 0
        var hi = count
        while lo < hi {
          let mid = (lo + hi) / 2
          let cell = fast_page.index_leaf_cell(raw, mid)?
          let record = decode_cell_prefix(snapshot, current, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload, keys.len())?
          let order = compare_prefix(record, target, keys, current)?
          if order < 0 { lo = mid + 1 } else { hi = mid }
        }
        if lo < count {
          let cell = fast_page.index_leaf_cell(raw, lo)?
          let found = decode_cell_record(snapshot, current, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload)?
          let result: KeyRecord? = KeyRecord(values: found)
          return Ok(result)
        }
        return Ok(ascend_candidate(stack))
      },
      pagecodec.InteriorIndex => {
        if validated != null {
          let in_hand: List[List[value.Value]] = validated ?? []
          var chosen = count
          var has_candidate = false
          var candidate: List[value.Value] = no_values()
          var found = false
          for i in range(count) {
            let order = compare_prefix(in_hand[i], target, keys, current)?
            if !found and order >= 0 {
              chosen = i
              has_candidate = true
              candidate = in_hand[i]
              found = true
            }
          }
          let right = raw.right_child ?? 0
          var child = right
          if chosen < count {
            let cell = fast_page.index_interior_cell(raw, chosen)?
            child = cell.left_child
          } else if right <= 0 {
            return Err(failure.DbError.Corrupt(page: current, message: "interior index page has no right child"))
          }
          let next_bounds = child_bounds_from_records(current_bounds, in_hand, chosen)
          stack += [SeekFrame(page_number: current, has_candidate: has_candidate, candidate: candidate)]
          current = child
          current_bounds = next_bounds
        } else {
          var lo = 0
          var hi = count
          while lo < hi {
            let mid = (lo + hi) / 2
            let cell = fast_page.index_interior_cell(raw, mid)?
            let record = decode_cell_prefix(snapshot, current, cell.payload_size, cell.local_payload, cell.overflow_page, max_payload, keys.len())?
            let order = compare_prefix(record, target, keys, current)?
            if order < 0 { lo = mid + 1 } else { hi = mid }
          }
          let chosen = lo
          let has_candidate = chosen < count
          var candidate: List[value.Value] = no_values()
          if chosen < count {
            let candidate_cell = fast_page.index_interior_cell(raw, chosen)?
            candidate = decode_cell_record(snapshot, current, candidate_cell.payload_size, candidate_cell.local_payload, candidate_cell.overflow_page, max_payload)?
          }
          let right = raw.right_child ?? 0
          var child = right
          if chosen < count {
            let child_cell = fast_page.index_interior_cell(raw, chosen)?
            child = child_cell.left_child
          } else if right <= 0 {
            return Err(failure.DbError.Corrupt(page: current, message: "interior index page has no right child"))
          }
          let next_bounds = interior_bounds_at(snapshot, current, raw, current_bounds, null, chosen, max_payload)?
          stack += [SeekFrame(page_number: current, has_candidate: has_candidate, candidate: candidate)]
          current = child
          current_bounds = next_bounds
        }
      },
      else => {
        return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not an index b-tree page"))
      },
    }
  }
}
