##! Index B-tree reader for ordinary indexes and WITHOUT ROWID tables. scan yields decoded key records in index order, forward or backward, including entries stored in interior cells because those are real entries. seek returns the first entry at or after a key prefix using ordering.compare_index with the caller's KeyPart list, honoring DESC and collations; the KeyPart list must cover the complete ordering including tie-breakers such as the rowid appended to an index record. Validation rejects wrong page kinds, depth over 20, path cycles, records shorter than the key parts, unsorted keys, duplicate keys and keys outside exclusive parent bounds with Corrupt naming the page. Records are returned raw; catalog concerns such as column mapping, omitted columns and REAL storage are not interpreted here.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.value
use src.storage.codec.ordering
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.tree.payload
use src.storage.tree.source
use src.storage.tree.types as tree

## One decoded index key record.
export type KeyRecord = {values: List[value.Value]}

type KeyBounds = {has_lo: Bool, lo: List[value.Value], has_hi: Bool, hi: List[value.Value]}
type Frame = {page_number: Int, data: pagecodec.BTreePage, records: List[List[value.Value]], next: Int, bounds: KeyBounds}
type Descent = {stack: List[Frame], remaining: Int}
type SeekFrame = {page_number: Int, has_candidate: Bool, candidate: List[value.Value]}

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
  match record.decode(full) {
    Ok(values) => Ok(values)
    Err(failure.DbError.Corrupt {message, ..}) => Err(failure.DbError.Corrupt(page: page_number, message: message))
    Err(other) => Err(other)
  }
}

pure validate_record(record: List[value.Value], keys: List[ordering.KeyPart], bounds: KeyBounds, has_prev: Bool, prev: List[value.Value], page_number: Int) -> Result[Unit, failure.DbError] {
  if record.len() < keys.len() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has {record.len()} values, fewer than {keys.len()} key parts"))
  }
  if bounds.has_lo {
    let order = compare_full(record, bounds.lo, keys, page_number)?
    if order <= 0 {
      return Err(failure.DbError.Corrupt(page: page_number, message: "index key is at or below its parent lower bound"))
    }
  }
  if bounds.has_hi {
    let order = compare_full(record, bounds.hi, keys, page_number)?
    if order >= 0 {
      return Err(failure.DbError.Corrupt(page: page_number, message: "index key is at or above its parent upper bound"))
    }
  }
  if has_prev {
    let order = compare_full(prev, record, keys, page_number)?
    if order >= 0 {
      return Err(failure.DbError.Corrupt(page: page_number, message: "index keys are not strictly increasing"))
    }
  }
  Ok(())
}

proc decode_page_records(snapshot: page.Snapshot, decoded: pagecodec.BTreePage, page_number: Int, keys: List[ordering.KeyPart], bounds: KeyBounds, max_payload: Int) -> Result[List[List[value.Value]], failure.DbError] {
  var records: List[List[value.Value]] = []
  var has_prev = false
  var prev: List[value.Value] = no_values()
  match decoded.kind {
    pagecodec.LeafIndex => {
      for cell in decoded.cells {
        match cell {
          pagecodec.IndexLeaf(c) => {
            let record = decode_cell_record(snapshot, page_number, c.payload_size, c.local_payload, c.overflow_page, max_payload)?
            validate_record(record, keys, bounds, has_prev, prev, page_number)?
            records += [record]
            prev = record
            has_prev = true
          }
          else => { return Err(failure.DbError.Corrupt(page: page_number, message: "non-index-leaf cell on a leaf index page")) }
        }
      }
      Ok(records)
    }
    pagecodec.InteriorIndex => {
      for cell in decoded.cells {
        match cell {
          pagecodec.IndexInterior(c) => {
            let record = decode_cell_record(snapshot, page_number, c.payload_size, c.local_payload, c.overflow_page, max_payload)?
            validate_record(record, keys, bounds, has_prev, prev, page_number)?
            records += [record]
            prev = record
            has_prev = true
          }
          else => { return Err(failure.DbError.Corrupt(page: page_number, message: "non-index-interior cell on an interior index page")) }
        }
      }
      let right = decoded.right_child ?? 0
      if right <= 0 {
        return Err(failure.DbError.Corrupt(page: page_number, message: "interior index page has no right child"))
      }
      Ok(records)
    }
    else => Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is not an index b-tree page"))
  }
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

## Returns the first index entry whose prefix at target.len() compares at or after target with ordering.compare_index, or null when none exists.
export proc seek(snapshot: page.Snapshot, root: Int, keys: List[ordering.KeyPart], target: List[value.Value], max_payload: Int) -> Result[KeyRecord?, failure.DbError] {
  if target.len() > keys.len() {
    return Err(failure.DbError.Mismatch(message: f"key prefix length {target.len()} exceeds {keys.len()} key parts"))
  }
  var stack: List[SeekFrame] = []
  var current = root
  var bounds = root_bounds()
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
    let image = source.read_page(snapshot, current)?
    let decoded = pagecodec.decode(image, current, snapshot.format.usable_size)?
    let records = decode_page_records(snapshot, decoded, current, keys, bounds, max_payload)?
    match decoded.kind {
      pagecodec.LeafIndex => {
        for record in records {
          let order = compare_prefix(record, target, keys, current)?
          if order >= 0 {
            let found: KeyRecord? = KeyRecord(values: record)
            return Ok(found)
          }
        }
        while stack.len() > 0 {
          let top = stack[stack.len() - 1]
          stack = stack[..stack.len() - 1]
          if top.has_candidate {
            let found: KeyRecord? = KeyRecord(values: top.candidate)
            return Ok(found)
          }
        }
        let absent: KeyRecord? = null
        return Ok(absent)
      }
      pagecodec.InteriorIndex => {
        let frame = Frame(page_number: current, data: decoded, records: records, next: 0, bounds: bounds)
        let count = records.len()
        var chosen = count
        var has_candidate = false
        var candidate: List[value.Value] = no_values()
        var found = false
        for i in range(count) {
          let order = compare_prefix(records[i], target, keys, current)?
          if !found and order >= 0 {
            chosen = i
            has_candidate = true
            candidate = records[i]
            found = true
          }
        }
        let bounds_next = child_bounds(frame, chosen)
        let child = child_page(frame, chosen)?
        stack += [SeekFrame(page_number: current, has_candidate: has_candidate, candidate: candidate)]
        current = child
        bounds = bounds_next
      }
      else => {
        return Err(failure.DbError.Corrupt(page: current, message: f"page {current} is not an index b-tree page"))
      }
    }
  }
}
