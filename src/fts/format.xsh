##! Decoders for FTS5 shadow records: structure, averages, docsize, segment leaves, doclists and position lists.
# Constants and decode rules follow SQLite 3.54.1 fts5_index.c and fts5_main.c (public domain).

use src.contracts.failure
use src.storage.codec.varint

## One segment leaf range within the FTS5 structure record.
export type SegmentRange = {segid: Int, first_page: Int, last_page: Int}

## One merge level: the leading merging segment count and every segment on the level.
export type MergeLevel = {merge: Int, segments: List[SegmentRange]}

## Decoded FTS5 structure record: configuration cookie, write counter and merge levels from newest to oldest.
export type Structure = {cookie: Int, write_counter: Int, levels: List[MergeLevel]}

## Decoded averages record: total row count and per-column token totals.
export type Averages = {rows: Int, column_totals: List[Int]}

## One doclist entry from a segment: its term bytes, rowid and encoded positions.
export type SegmentEntry = {term: Bytes, rowid: Int, positions: List[Int]}

const MAX_SEGMENT = 2000
const MAX_PGNO = 2147483392
const SEGMENT_ROWID_STRIDE = 137438953472
const PAGE_MASK = 2147483647
const COLUMN_MASK = 4611686018427387904
const MAX_POSITION_DELTA = 2147483647

type LeafPage = {
  data: Bytes,
  sz_leaf: Int,
  nn: Int,
  first_rowid_off: Int,
  first_term_off: Int,
  pgidx_off0: Int,
  has_pgidx: Bool,
}

type SegState = {
  segid: Int,
  first_page: Int,
  last_page: Int,
  active: Bool,
  leaf: LeafPage,
  page_no: Int,
  leaf_offset: Int,
  pgidx_off: Int,
  end_of_doclist: Int,
  term: Bytes,
  rowid: Int,
  npos: Int,
  has_entry: Bool,
  at_eof: Bool,
}

pure corrupt(message: Str) -> failure.DbError {
  failure.DbError.Corrupt(page: 0, message: message)
}

pure empty_leaf() -> LeafPage {
  LeafPage(data: b"", sz_leaf: 0, nn: 0, first_rowid_off: 0, first_term_off: 0, pgidx_off0: 0, has_pgidx: false)
}

pure u16_be(data: Bytes, offset: Int) -> Int {
  let high = data.byte_at(offset) ?? 0
  let low = data.byte_at(offset + 1) ?? 0
  high * 256 + low
}

pure u32_be(data: Bytes, offset: Int) -> Int {
  let b0 = data.byte_at(offset) ?? 0
  let b1 = data.byte_at(offset + 1) ?? 0
  let b2 = data.byte_at(offset + 2) ?? 0
  let b3 = data.byte_at(offset + 3) ?? 0
  b0 * 16777216 + b1 * 65536 + b2 * 256 + b3
}

pure varint_at(data: Bytes, offset: Int, limit: Int) -> Result[varint.DecodedVarint, failure.DbError] {
  if offset < 0 or offset >= limit or limit > data.len() {
    return Err(corrupt("fts5: varint is outside the record"))
  }
  match varint.decode_at(data, offset) {
    Ok(decoded) => if decoded.next > limit {
      Err(corrupt("fts5: varint crosses the record boundary"))
    } else {
      Ok(decoded)
    },
    Err(_) => Err(corrupt("fts5: truncated varint")),
  }
}

pure add_wrap(left: Int, right: Int) -> Int {
  let left_low = left.word_and(4294967295)
  let right_low = right.word_and(4294967295)
  let low_sum = left_low + right_low
  let carry = low_sum.word_shr(32)
  let low = low_sum.word_and(4294967295)
  let left_high = left.word_shr(32).word_and(4294967295)
  let right_high = right.word_shr(32).word_and(4294967295)
  let high = (left_high + right_high + carry).word_and(4294967295)
  high.word_shl(32).word_or(low)
}

## Returns the %_data rowid holding leaf page pgno of segment segid.
export pure segment_rowid(segid: Int, pgno: Int) -> Int {
  segid * SEGMENT_ROWID_STRIDE + pgno
}

## Decodes the structure record stored at %_data rowid 10.
export pure decode_structure(data: Bytes) -> Result[Structure, failure.DbError] {
  if data.len() < 4 {
    return Err(corrupt("fts5: structure record is too short"))
  }
  let cookie = u32_be(data, 0)
  var pos = 4
  if data.len() >= 8 and (data.byte_at(4) ?? 0) == 255 and (data.byte_at(5) ?? 0) == 0 and (data.byte_at(6) ?? 0) == 0 and (data.byte_at(7) ?? 0) == 1 {
    return Err(failure.DbError.Unsupported(feature: "fts5-contentless", message: "fts5 structure v2 records are not supported"))
  }
  let level_varint = varint_at(data, pos, data.len())?
  var n_level = level_varint.value
  pos = level_varint.next
  let segment_varint = varint_at(data, pos, data.len())?
  var n_segment = segment_varint.value
  pos = segment_varint.next
  let counter_varint = varint_at(data, pos, data.len())?
  let write_counter = counter_varint.value
  pos = counter_varint.next
  if n_level < 0 or n_level > MAX_SEGMENT {
    return Err(corrupt("fts5: corrupt structure record level count"))
  }
  if n_segment < 0 or n_segment > MAX_SEGMENT {
    return Err(corrupt("fts5: corrupt structure record segment count"))
  }
  var levels: List[MergeLevel] = []
  var total_seen = 0
  var previous_merge = 0
  for level_index in range(n_level) {
    let merge_varint = varint_at(data, pos, data.len())?
    let merge_count = merge_varint.value
    pos = merge_varint.next
    let total_varint = varint_at(data, pos, data.len())?
    let total_count = total_varint.value
    pos = total_varint.next
    if merge_count < 0 or total_count < 0 or total_count > MAX_SEGMENT or merge_count > total_count {
      return Err(corrupt("fts5: corrupt structure record level"))
    }
    if level_index > 0 and previous_merge != 0 and total_count == 0 {
      return Err(corrupt("fts5: empty merge level in structure record"))
    }
    if level_index == n_level - 1 and merge_count != 0 {
      return Err(corrupt("fts5: oldest structure level cannot be merging"))
    }
    previous_merge = merge_count
    var segments: List[SegmentRange] = []
    for segment_index in range(total_count) {
      let id_varint = varint_at(data, pos, data.len())?
      let segid = id_varint.value
      pos = id_varint.next
      let first_varint = varint_at(data, pos, data.len())?
      let first_page = first_varint.value
      pos = first_varint.next
      let last_varint = varint_at(data, pos, data.len())?
      let last_page = last_varint.value
      pos = last_varint.next
      if segid <= 0 or segid > 65535 {
        return Err(corrupt("fts5: segment id is out of range"))
      }
      if last_page < first_page or last_page > MAX_PGNO {
        return Err(corrupt("fts5: segment page range is invalid"))
      }
      segments += [SegmentRange(segid: segid, first_page: first_page, last_page: last_page)]
    }
    total_seen += total_count
    levels += [MergeLevel(merge: merge_count, segments: segments)]
  }
  if total_seen != n_segment {
    return Err(corrupt("fts5: structure record segment total does not match its levels"))
  }
  if pos != data.len() {
    return Err(corrupt("fts5: structure record has trailing bytes"))
  }
  Ok(Structure(cookie: cookie, write_counter: write_counter, levels: levels))
}

## Decodes the averages record stored at %_data rowid 1 for column_count columns.
export pure decode_averages(data: Bytes, column_count: Int) -> Result[Averages, failure.DbError] {
  var totals: List[Int] = []
  for i in range(column_count) {
    totals += [0]
  }
  if data.len() == 0 {
    return Ok(Averages(rows: 0, column_totals: totals))
  }
  let rows_varint = varint_at(data, 0, data.len())?
  let rows = rows_varint.value
  if rows < 0 {
    return Err(corrupt("fts5: averages record has a negative row count"))
  }
  var pos = rows_varint.next
  for i in range(column_count) {
    let value_varint = varint_at(data, pos, data.len())?
    let value = value_varint.value
    if value < 0 {
      return Err(corrupt("fts5: averages record has a negative column total"))
    }
    totals[i] = value
    pos = value_varint.next
  }
  if pos != data.len() {
    return Err(corrupt("fts5: averages record has trailing bytes"))
  }
  Ok(Averages(rows: rows, column_totals: totals))
}

## Decodes one %_docsize blob: one token count varint per column.
export pure decode_docsize(data: Bytes, column_count: Int) -> Result[List[Int], failure.DbError] {
  var sizes: List[Int] = []
  var pos = 0
  for i in range(column_count) {
    let value_varint = varint_at(data, pos, data.len())?
    let value = value_varint.value
    if value < 0 {
      return Err(corrupt("fts5: docsize record has a negative token count"))
    }
    sizes += [value]
    pos = value_varint.next
  }
  if pos != data.len() {
    return Err(corrupt("fts5: docsize record has trailing bytes"))
  }
  Ok(sizes)
}

## Decodes a position list into encoded positions (column shifted 32 bits plus offset).
export pure decode_positions(data: Bytes, column_count: Int) -> Result[List[Int], failure.DbError] {
  var positions: List[Int] = []
  var pos = 0
  var current = 0
  while pos < data.len() {
    let first_varint = varint_at(data, pos, data.len())?
    let value = first_varint.value
    pos = first_varint.next
    if value <= 0 {
      return Err(corrupt("fts5: invalid position-list marker"))
    }
    if value == 1 {
      let col_varint = varint_at(data, pos, data.len())?
      let column = col_varint.value
      pos = col_varint.next
      if column < 0 or column >= column_count {
        return Err(corrupt("fts5: position-list column is out of range"))
      }
      let delta_varint = varint_at(data, pos, data.len())?
      let delta = delta_varint.value
      pos = delta_varint.next
      if delta < 2 or delta > MAX_POSITION_DELTA {
        return Err(corrupt("fts5: invalid position-list offset"))
      }
      current = column * 4294967296 + delta - 2
      positions += [current]
    } else {
      if value > MAX_POSITION_DELTA {
        return Err(corrupt("fts5: invalid position-list delta"))
      }
      let column = current / 4294967296
      let previous_offset = current.word_and(PAGE_MASK)
      let offset = (previous_offset + value - 2).word_and(PAGE_MASK)
      current = column * 4294967296 + offset
      positions += [current]
    }
  }
  Ok(positions)
}

pure parse_leaf(segid: Int, pgno: Int, leaves: Map[Bytes]) -> Result[LeafPage, failure.DbError] {
  let key = f"{segment_rowid(segid, pgno)}"
  let data = match leaves.get(key) {
    Ok(blob) => blob,
    Err(_) => { return Err(corrupt(f"fts5: missing leaf page {pgno} of segment {segid}")) },
  }
  let nn = data.len()
  if nn < 4 {
    return Err(corrupt(f"fts5: leaf page {pgno} of segment {segid} is too short"))
  }
  let sz_leaf = u16_be(data, 2)
  let first_rowid_off = u16_be(data, 0)
  if sz_leaf < 4 or sz_leaf > nn {
    return Err(corrupt(f"fts5: leaf page {pgno} of segment {segid} has an invalid logical size"))
  }
  if first_rowid_off != 0 and (first_rowid_off < 4 or first_rowid_off >= sz_leaf) {
    return Err(corrupt(f"fts5: leaf page {pgno} of segment {segid} has an invalid rowid offset"))
  }
  let has_pgidx = sz_leaf < nn
  if has_pgidx {
    let term_varint = varint_at(data, sz_leaf, nn)?
    let first_term_off = term_varint.value
    if first_term_off < 4 or first_term_off >= sz_leaf {
      return Err(corrupt(f"fts5: leaf page {pgno} of segment {segid} has an invalid term offset"))
    }
    Ok(LeafPage(data: data, sz_leaf: sz_leaf, nn: nn, first_rowid_off: first_rowid_off, first_term_off: first_term_off, pgidx_off0: term_varint.next, has_pgidx: true))
  } else {
    Ok(LeafPage(data: data, sz_leaf: sz_leaf, nn: nn, first_rowid_off: first_rowid_off, first_term_off: 0, pgidx_off0: sz_leaf, has_pgidx: false))
  }
}

pure next_page(state: SegState, leaves: Map[Bytes]) -> Result[SegState, failure.DbError] {
  let next_number = state.page_no + 1
  if next_number > state.last_page {
    let done = state
    return Ok(SegState(segid: done.segid, first_page: done.first_page, last_page: done.last_page, active: false, leaf: empty_leaf(), page_no: done.page_no, leaf_offset: 0, pgidx_off: 0, end_of_doclist: 0, term: done.term, rowid: done.rowid, npos: 0, has_entry: false, at_eof: true))
  }
  let leaf = parse_leaf(state.segid, next_number, leaves)?
  var updated = state
  updated.page_no = next_number
  updated.leaf = leaf
  updated.active = true
  if leaf.has_pgidx {
    updated.pgidx_off = leaf.pgidx_off0
    updated.end_of_doclist = leaf.first_term_off
  } else {
    updated.pgidx_off = leaf.sz_leaf
    updated.end_of_doclist = leaf.nn + 1
  }
  Ok(updated)
}

pure load_npos(state: SegState) -> Result[SegState, failure.DbError] {
  let leaf = state.leaf
  let size_varint = varint_at(leaf.data, state.leaf_offset, leaf.sz_leaf)?
  let nsz = size_varint.value
  if nsz < 0 or nsz > MAX_POSITION_DELTA {
    return Err(corrupt("fts5: invalid position-list size"))
  }
  var updated = state
  updated.npos = nsz.word_shr(1)
  updated.leaf_offset = size_varint.next
  Ok(updated)
}

pure load_term(state_in: SegState, leaves: Map[Bytes], n_keep: Int) -> Result[SegState, failure.DbError] {
  var state = state_in
  if !state.active {
    return Err(corrupt("fts5: term starts past the end of a segment"))
  }
  var leaf = state.leaf
  var i_off = state.leaf_offset
  if i_off < 0 or i_off >= leaf.sz_leaf {
    return Err(corrupt("fts5: term header is outside the leaf"))
  }
  let suffix_varint = varint_at(leaf.data, i_off, leaf.sz_leaf)?
  let n_new = suffix_varint.value
  let suffix_start = suffix_varint.next
  if n_new <= 0 or suffix_start + n_new > leaf.sz_leaf {
    return Err(corrupt("fts5: invalid term length"))
  }
  if n_keep < 0 or n_keep > state.term.len() {
    return Err(corrupt("fts5: term prefix is longer than the previous term"))
  }
  let prefix = state.term[..n_keep]
  let suffix = leaf.data[suffix_start..suffix_start + n_new]
  let term = bytes.concat([prefix, suffix])
  let term_end = suffix_start + n_new
  state.term = term
  state.leaf_offset = term_end
  if state.pgidx_off >= leaf.nn {
    state.end_of_doclist = leaf.nn + 1
  } else {
    let extra_varint = varint_at(leaf.data, state.pgidx_off, leaf.nn)?
    state.pgidx_off = extra_varint.next
    let extra = extra_varint.value
    if extra < 0 or state.end_of_doclist + extra > leaf.nn + 1 {
      return Err(corrupt("fts5: page index overflows the leaf"))
    }
    state.end_of_doclist = state.end_of_doclist + extra
  }
  var row_off = state.leaf_offset
  while row_off >= leaf.sz_leaf {
    state = next_page(state, leaves)?
    if !state.active {
      return Err(corrupt("fts5: term doclist rowid is missing"))
    }
    leaf = state.leaf
    row_off = 4
  }
  let rowid_varint = varint_at(leaf.data, row_off, leaf.sz_leaf)?
  state.rowid = rowid_varint.value
  state.leaf_offset = rowid_varint.next
  Ok(state)
}

pure advance(state_in: SegState, leaves: Map[Bytes]) -> Result[SegState, failure.DbError] {
  var state = state_in
  if !state.active or state.at_eof {
    state.has_entry = false
    return Ok(state)
  }
  var leaf = state.leaf
  let n = leaf.sz_leaf
  var i_off = state.leaf_offset + state.npos
  var new_term = false
  var n_keep = 0
  if i_off < n {
    if i_off >= state.end_of_doclist {
      new_term = true
      if i_off != leaf.first_term_off {
        let keep_varint = varint_at(leaf.data, i_off, n)?
        n_keep = keep_varint.value
        if n_keep < 0 or n_keep > state.term.len() {
          return Err(corrupt("fts5: term prefix is longer than the previous term"))
        }
        i_off = keep_varint.next
      }
    } else {
      let delta_varint = varint_at(leaf.data, i_off, n)?
      i_off = delta_varint.next
      state.rowid = add_wrap(state.rowid, delta_varint.value)
    }
    state.leaf_offset = i_off
  } else {
    var found = false
    var next_off = 0
    while !found {
      state = next_page(state, leaves)?
      if !state.active {
        state.has_entry = false
        state.at_eof = true
        return Ok(state)
      }
      leaf = state.leaf
      if leaf.first_rowid_off != 0 and leaf.first_rowid_off < leaf.sz_leaf {
        let row_varint = varint_at(leaf.data, leaf.first_rowid_off, leaf.sz_leaf)?
        state.rowid = row_varint.value
        state.leaf_offset = row_varint.next
        next_off = row_varint.next
        found = true
      } else if leaf.has_pgidx {
        next_off = leaf.first_term_off
        state.leaf_offset = next_off
        state.end_of_doclist = next_off
        new_term = true
        found = true
      }
    }
    state.leaf_offset = next_off
  }
  if new_term {
    state = load_term(state, leaves, n_keep)?
    state = load_npos(state)?
  } else {
    state = load_npos(state)?
  }
  state.has_entry = true
  Ok(state)
}

pure read_poslist(state: SegState, leaves: Map[Bytes], column_count: Int) -> Result[List[Int], failure.DbError] {
  if state.npos == 0 {
    return Ok([])
  }
  var remaining = state.npos
  var chunks: List[Bytes] = []
  let leaf = state.leaf
  if state.leaf_offset < 0 or state.leaf_offset > leaf.sz_leaf {
    return Err(corrupt("fts5: position list starts outside the leaf"))
  }
  let first_available = leaf.sz_leaf - state.leaf_offset
  let first_take = if remaining < first_available { remaining } else { first_available }
  if first_take > 0 {
    chunks += [leaf.data[state.leaf_offset..state.leaf_offset + first_take]]
  }
  remaining -= first_take
  var pgno = state.page_no
  while remaining > 0 {
    pgno += 1
    if pgno > state.last_page {
      return Err(corrupt("fts5: position list crosses the last leaf of a segment"))
    }
    let page = parse_leaf(state.segid, pgno, leaves)?
    let available = page.sz_leaf - 4
    if available < 0 {
      return Err(corrupt("fts5: continuation leaf has an invalid logical size"))
    }
    let take = if remaining < available { remaining } else { available }
    if take > 0 {
      chunks += [page.data[4..4 + take]]
    }
    remaining -= take
  }
  let joined = bytes.concat(chunks)
  decode_positions(joined, column_count)
}

pure init_segment(segid: Int, first_page: Int, last_page: Int, leaves: Map[Bytes]) -> Result[SegState, failure.DbError] {
  var state = SegState(segid: segid, first_page: first_page, last_page: last_page, active: false, leaf: empty_leaf(), page_no: first_page - 1, leaf_offset: 0, pgidx_off: 0, end_of_doclist: 0, term: b"", rowid: 0, npos: 0, has_entry: false, at_eof: false)
  if first_page == 0 or first_page > last_page {
    state.has_entry = false
    state.at_eof = true
    return Ok(state)
  }
  var scanning = true
  while scanning {
    state = next_page(state, leaves)?
    if !state.active {
      scanning = false
    } else if state.leaf.nn != 4 {
      scanning = false
    }
  }
  if !state.active {
    state.has_entry = false
    state.at_eof = true
    return Ok(state)
  }
  let leaf = state.leaf
  if !leaf.has_pgidx or leaf.first_term_off != 4 {
    return Err(corrupt(f"fts5: first leaf of segment {segid} has an invalid term offset"))
  }
  state.leaf_offset = 4
  state.end_of_doclist = 4
  state.pgidx_off = leaf.pgidx_off0
  state.term = b""
  state = load_term(state, leaves, 0)?
  state = load_npos(state)?
  state.has_entry = true
  Ok(state)
}

## Decodes every doclist entry of one segment in leaf order.
export pure decode_segment(segid: Int, first_page: Int, last_page: Int, leaves: Map[Bytes], column_count: Int) -> Result[List[SegmentEntry], failure.DbError] {
  var state = init_segment(segid, first_page, last_page, leaves)?
  var entries: List[SegmentEntry] = []
  var running = state.has_entry
  while running {
    let positions = read_poslist(state, leaves, column_count)?
    entries += [SegmentEntry(term: state.term, rowid: state.rowid, positions: positions)]
    state = advance(state, leaves)?
    running = state.has_entry
  }
  Ok(entries)
}
