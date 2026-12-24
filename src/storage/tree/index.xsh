##! Index B-tree reader for ordinary indexes and WITHOUT ROWID tables. scan yields decoded key records in index order, forward or backward, including entries stored in interior cells because those are real entries. seek returns the first entry at or after a key prefix using ordering.compare_index with the caller's KeyPart list, honoring DESC and collations; the KeyPart list must cover the complete ordering including tie-breakers such as the rowid appended to an index record. Validation rejects wrong page kinds, depth over 20, path cycles, records shorter than the key parts, unsorted keys, duplicate keys and keys outside exclusive parent bounds with Corrupt naming the page. Records are returned raw; catalog concerns such as column mapping, omitted columns and REAL storage are not interpreted here.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.value
use src.storage.codec.ordering
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.codec.varint
use src.storage.tree.payload
use src.storage.tree.source
use src.storage.tree.types as tree

## One decoded index key record.
export type KeyRecord = {values: List[value.Value]}

type KeyBounds = {has_lo: Bool, lo: List[value.Value], has_hi: Bool, hi: List[value.Value]}
type Frame = {page_number: Int, data: pagecodec.BTreePage, records: List[List[value.Value]], next: Int, bounds: KeyBounds}
type Descent = {stack: List[Frame], remaining: Int}
type SeekFrame = {page_number: Int, has_candidate: Bool, candidate: List[value.Value]}
type RawPage = {page_number: Int, leaf: Bool, cell_count: Int, ptr_start: Int, content_start: Int, usable_size: Int, right_child: Int, image: Bytes, bytes: Bytes, bounds: KeyBounds}
type RawCell = {values: List[value.Value], child: Int}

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

pure raw_u8(data: Bytes, offset: Int) -> Int {
  data.byte_at(offset) ?? 0
}

pure raw_u16(data: Bytes, offset: Int, page_number: Int) -> Result[Int, failure.DbError] {
  if offset < 0 or offset > data.len() - 2 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index page header is truncated"))
  }
  Ok(raw_u8(data, offset) * 256 + raw_u8(data, offset + 1))
}

pure raw_u32(data: Bytes, offset: Int, page_number: Int) -> Result[Int, failure.DbError] {
  if offset < 0 or offset > data.len() - 4 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index page header is truncated"))
  }
  let a = raw_u8(data, offset)
  let b = raw_u8(data, offset + 1)
  let c = raw_u8(data, offset + 2)
  let d = raw_u8(data, offset + 3)
  Ok(a * 16777216 + b * 65536 + c * 256 + d)
}

proc raw_page(snapshot: page.Snapshot, page_number: Int, bounds: KeyBounds) -> Result[RawPage, failure.DbError] {
  let image = source.read_page(snapshot, page_number)?
  let page_size = image.len()
  let usable = snapshot.format.usable_size
  if usable < 480 or usable > page_size or page_size - usable > 255 {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"invalid usable size {usable} for page size {page_size}"))
  }
  let bytes = image[..usable]
  let header = pagecodec.header_offset(page_number)
  if header + 8 > usable {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index b-tree header exceeds usable size"))
  }
  let raw_type = raw_u8(bytes, header)
  let leaf = if raw_type == 10 { true } else if raw_type == 2 { false } else {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is not an index b-tree page"))
  }
  let header_size = if leaf { 8 } else { 12 }
  if header + header_size > usable {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index b-tree header exceeds usable size"))
  }
  let cell_count = raw_u16(bytes, header + 3, page_number)?
  let content_raw = raw_u16(bytes, header + 5, page_number)?
  let content_start = if content_raw == 0 { 65536 } else { content_raw }
  let ptr_start = header + header_size
  if cell_count > (usable - ptr_start) / 2 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index cell count exceeds the pointer array"))
  }
  let ptr_end = ptr_start + cell_count * 2
  if content_start < ptr_end or content_start > usable {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index cell content offset is outside the page"))
  }
  if raw_u8(bytes, header + 7) > 60 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "index fragmented byte count exceeds 60"))
  }
  var right_child = 0
  if !leaf {
    right_child = raw_u32(bytes, header + 8, page_number)?
    if right_child <= 0 or right_child == page_number or pagecodec.is_lock_byte_page(right_child, page_size) {
      return Err(failure.DbError.Corrupt(page: page_number, message: "interior index page has an invalid right child"))
    }
  }
  Ok(RawPage(
    page_number: page_number,
    leaf: leaf,
    cell_count: cell_count,
    ptr_start: ptr_start,
    content_start: content_start,
    usable_size: usable,
    right_child: right_child,
    image: image,
    bytes: bytes,
    bounds: bounds,
  ))
}

proc raw_decode_cell(snapshot: page.Snapshot, raw: RawPage, index: Int, keys: List[ordering.KeyPart], max_payload: Int) -> Result[RawCell, failure.DbError] {
  if index < 0 or index >= raw.cell_count {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: f"index cell index {index} is outside the page"))
  }
  let cell_offset = raw_u16(raw.bytes, raw.ptr_start + index * 2, raw.page_number)?
  if cell_offset < raw.content_start or cell_offset >= raw.usable_size {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index cell offset is outside the cell content area"))
  }
  var pos = cell_offset
  var child = 0
  if !raw.leaf {
    child = raw_u32(raw.bytes, pos, raw.page_number)?
    if child <= 0 or child == raw.page_number or pagecodec.is_lock_byte_page(child, snapshot.format.page_size) {
      return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index interior cell has an invalid left child"))
    }
    pos += 4
  }
  if pos < 0 or pos >= raw.usable_size {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index cell payload header is outside the page"))
  }
  let payload_var = match varint.decode_at(raw.bytes, pos) {
    Ok(decoded) => decoded
    Err(_) => { return Err(failure.DbError.Corrupt(page: raw.page_number, message: "truncated varint in index cell")) }
  }
  let payload_size = payload_var.value
  if payload_size < 0 {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "negative index payload size"))
  }
  let local_len = match pagecodec.index_local_length(raw.usable_size, payload_size) {
    Ok(length) => length
    Err(_) => { return Err(failure.DbError.Corrupt(page: raw.page_number, message: "invalid index payload size")) }
  }
  let body_start = payload_var.next
  if local_len < 0 or local_len > raw.usable_size or body_start > raw.usable_size - local_len {
    return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index cell payload exceeds the page"))
  }
  let body_end = body_start + local_len
  var overflow_page: Int? = null
  if local_len < payload_size {
    if body_end > raw.usable_size - 4 {
      return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index overflow link exceeds the page"))
    }
    let next_page = raw_u32(raw.bytes, body_end, raw.page_number)?
    if next_page <= 0 or next_page == raw.page_number or pagecodec.is_lock_byte_page(next_page, snapshot.format.page_size) {
      return Err(failure.DbError.Corrupt(page: raw.page_number, message: "index cell has an invalid overflow link"))
    }
    overflow_page = next_page
  }
  let local_payload = raw.bytes[body_start..body_end]
  let full = payload.assemble_payload(snapshot, raw.page_number, payload_size, local_payload, overflow_page, max_payload)?
  let values = match record.decode(full) {
    Ok(decoded) => decoded
    Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: raw.page_number, message: message)) }
    Err(other) => { return Err(other) }
  }
  validate_record(values, keys, raw.bounds, false, no_values(), raw.page_number)?
  Ok(RawCell(values: values, child: child))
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
    let raw = raw_page(snapshot, current, bounds)?
    if raw.cell_count <= 16 {
      let decoded = pagecodec.decode(raw.image, current, snapshot.format.usable_size)?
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
          return Ok(ascend_candidate(stack))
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
    } else if raw.leaf {
      var lo = 0
      var hi = raw.cell_count
      while lo < hi {
        let mid = (lo + hi) / 2
        let cell = raw_decode_cell(snapshot, raw, mid, keys, max_payload)?
        let order = compare_prefix(cell.values, target, keys, current)?
        if order < 0 {
          lo = mid + 1
        } else {
          hi = mid
        }
      }
      if lo < raw.cell_count {
        let cell = raw_decode_cell(snapshot, raw, lo, keys, max_payload)?
        let found: KeyRecord? = KeyRecord(values: cell.values)
        return Ok(found)
      }
      return Ok(ascend_candidate(stack))
    } else {
      var lo = 0
      var hi = raw.cell_count
      while lo < hi {
        let mid = (lo + hi) / 2
        let cell = raw_decode_cell(snapshot, raw, mid, keys, max_payload)?
        let order = compare_prefix(cell.values, target, keys, current)?
        if order < 0 {
          lo = mid + 1
        } else {
          hi = mid
        }
      }
      let chosen = lo
      var prev_values: List[value.Value] = no_values()
      if chosen > 0 {
        let prev = raw_decode_cell(snapshot, raw, chosen - 1, keys, max_payload)?
        prev_values = prev.values
      }
      var chosen_values: List[value.Value] = no_values()
      var chosen_child = raw.right_child
      if chosen < raw.cell_count {
        let selected = raw_decode_cell(snapshot, raw, chosen, keys, max_payload)?
        chosen_values = selected.values
        chosen_child = selected.child
      }
      var has_lo = bounds.has_lo
      var lo_value = bounds.lo
      var has_hi = bounds.has_hi
      var hi_value = bounds.hi
      if chosen > 0 {
        has_lo = true
        lo_value = prev_values
      }
      var has_candidate = false
      if chosen < raw.cell_count {
        has_hi = true
        hi_value = chosen_values
        has_candidate = true
      }
      stack += [SeekFrame(page_number: current, has_candidate: has_candidate, candidate: chosen_values)]
      current = chosen_child
      bounds = KeyBounds(has_lo: has_lo, lo: lo_value, has_hi: has_hi, hi: hi_value)
    }
  }
}
