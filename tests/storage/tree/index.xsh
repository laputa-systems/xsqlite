use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.value
use src.storage.codec.ordering
use src.storage.codec.page as page
use src.storage.codec.record
use src.storage.tree.index
use src.storage.tree.types as tree

pure make_snapshot(overlay: Map[Bytes], page_count: Int) -> cpage.Snapshot {
  cpage.Snapshot(
    path: null,
    base: cpage.Generation(change_counter: 1, page_count: page_count, wal_salt: null, wal_frame: 0),
    format: cpage.PageFormat(page_size: 512, usable_size: 512),
    page_count: page_count,
    overlay: overlay,
    frames: {},
    wal_path: null,
  )
}

pure binary_part() -> ordering.KeyPart {
  ordering.KeyPart(collation: value.Binary, descending: false)
}

pure desc_part() -> ordering.KeyPart {
  ordering.KeyPart(collation: value.Binary, descending: true)
}

pure nocase_part() -> ordering.KeyPart {
  ordering.KeyPart(collation: value.NoCase, descending: false)
}

pure int_key(number: Int) -> List[value.Value] {
  [value.SqlInt(number)]
}

pure text_pair(text: Str, number: Int) -> List[value.Value] {
  [value.SqlText(bytes.from_text(text)), value.SqlInt(number)]
}

pure index_leaf_image(page_number: Int, records: List[List[value.Value]]) -> Result[Bytes, failure.DbError] {
  var cells: List[page.Cell] = []
  for rec in records {
    let encoded = record.encode(rec)?
    cells += [page.IndexLeaf(page.IndexLeafCell(payload_size: encoded.len(), local_payload: encoded, overflow_page: null))]
  }
  page.encode(page.PageContent(kind: page.LeafIndex, cells: cells, right_child: null), page_number, 512, 512, null)
}

pure index_interior_image(page_number: Int, records: List[List[value.Value]], children: List[Int], right: Int) -> Result[Bytes, failure.DbError] {
  var cells: List[page.Cell] = []
  for i in range(records.len()) {
    let encoded = record.encode(records[i])?
    cells += [page.IndexInterior(page.IndexInteriorCell(left_child: children[i], payload_size: encoded.len(), local_payload: encoded, overflow_page: null))]
  }
  page.encode(page.PageContent(kind: page.InteriorIndex, cells: cells, right_child: right), page_number, 512, 512, null)
}

proc collect_records(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], direction: tree.Direction, max_payload: Int) -> Result[List[List[value.Value]]] {
  var out: List[List[value.Value]] = []
  for entry in index.scan(snapshot, root, keys, direction, max_payload) {
    out += [entry.values]
  }
  Ok(out)
}

pure int_at(record: List[value.Value], index: Int) -> Int {
  match record[index] {
    value.SqlInt(number) => number
    else => -1
  }
}

pure first_ints(records: List[List[value.Value]]) -> List[Int] {
  var out: List[Int] = []
  for rec in records {
    out += [int_at(rec, 0)]
  }
  out
}

proc corrupt_index(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], direction: tree.Direction, max_payload: Int, page_number: Int) -> Bool {
  let outcome = collect_records(snapshot, root, keys, direction, max_payload)
  match outcome {
    Err(failure.DbError.Corrupt {page, ..}) => page == page_number
    else => false
  }
}

pure basic_asc_tree() -> Result[Map[Bytes], failure.DbError] {
  var overlay: Map[Bytes] = {}
  overlay["3"] = index_leaf_image(3, [int_key(1), int_key(5)])?
  overlay["4"] = index_leaf_image(4, [int_key(12), int_key(15)])?
  overlay["5"] = index_leaf_image(5, [int_key(22), int_key(25)])?
  overlay["6"] = index_leaf_image(6, [int_key(31), int_key(40)])?
  overlay["2"] = index_interior_image(2, [int_key(10), int_key(20), int_key(30)], [3, 4, 5], 6)?
  Ok(overlay)
}

test index_scans_include_interior_keys { |_|
  let snap = make_snapshot(basic_asc_tree()?, 6)
  let keys = [binary_part()]
  let forward = collect_records(snap, 2, keys, tree.Forward, 1000)?
  assert first_ints(forward) == [1, 5, 10, 12, 15, 20, 22, 25, 30, 31, 40], "forward index scan includes interior keys in order"
  let backward = collect_records(snap, 2, keys, tree.Backward, 1000)?
  assert first_ints(backward) == [40, 31, 30, 25, 22, 20, 15, 12, 10, 5, 1], "backward index scan includes interior keys in reverse"
  assert corrupt_index(snap, 2, keys, tree.Forward, 1000, 2) == false, "valid tree is not corrupt"
}

test index_seek_prefix_and_misses { |_|
  let snap = make_snapshot(basic_asc_tree()?, 6)
  let keys = [binary_part()]
  for probe in [
    [0, 1],
    [1, 1],
    [9, 10],
    [10, 10],
    [11, 12],
    [12, 12],
    [13, 15],
    [16, 20],
    [30, 30],
    [31, 31],
    [40, 40],
  ] {
    let found = index.seek(snap, 2, keys, [value.SqlInt(probe[0])], 1000)?
    assert found != null, f"seek finds an entry for {probe[0]}"
    let entry = found ?? index.KeyRecord(values: [])
    let value_ok = match entry.values[0] {
      value.SqlInt(number) => number == probe[1]
      else => false
    }
    assert value_ok, f"seek for {probe[0]} lands on {probe[1]}"
  }
  let after = index.seek(snap, 2, keys, [value.SqlInt(41)], 1000)?
  assert after == null, "seek after the last entry returns null"
  let empty_prefix = index.seek(snap, 2, keys, [], 1000)?
  assert empty_prefix != null, "an empty key prefix finds the first entry"
  let longer = index.seek(snap, 2, keys, [value.SqlInt(1), value.SqlInt(2)], 1000)
  let mismatch = match longer {
    Err(failure.DbError.Mismatch {..}) => true
    else => false
  }
  assert mismatch, "a target longer than the key parts is Mismatch"
}

test index_desc_and_nocase_seek { |_|
  var desc_overlay: Map[Bytes] = {}
  desc_overlay["3"] = index_leaf_image(3, [int_key(40), int_key(35)])?
  desc_overlay["4"] = index_leaf_image(4, [int_key(20)])?
  desc_overlay["5"] = index_leaf_image(5, [int_key(10), int_key(5)])?
  desc_overlay["2"] = index_interior_image(2, [int_key(30), int_key(15)], [3, 4], 5)?
  let desc_snap = make_snapshot(desc_overlay, 5)
  let desc_keys = [desc_part()]
  let forward = collect_records(desc_snap, 2, desc_keys, tree.Forward, 1000)?
  assert first_ints(forward) == [40, 35, 30, 20, 15, 10, 5], "DESC index scans in descending key order"
  let backward = collect_records(desc_snap, 2, desc_keys, tree.Backward, 1000)?
  assert first_ints(backward) == [5, 10, 15, 20, 30, 35, 40], "DESC backward scan is ascending"
  let probe_20 = index.seek(desc_snap, 2, desc_keys, [value.SqlInt(20)], 1000)?
  assert probe_20 != null, "DESC seek finds an exact entry"
  let exact = probe_20 ?? index.KeyRecord(values: [])
  assert int_at(exact.values, 0) == 20, "DESC seek exact value"
  let probe_25 = index.seek(desc_snap, 2, desc_keys, [value.SqlInt(25)], 1000)?
  assert probe_25 != null, "DESC seek finds an entry around a gap"
  let gap = probe_25 ?? index.KeyRecord(values: [])
  assert int_at(gap.values, 0) == 20, "DESC seek from 25 lands on 20"
  let probe_50 = index.seek(desc_snap, 2, desc_keys, [value.SqlInt(50)], 1000)?
  assert probe_50 != null, "DESC seek before the first value finds the first entry"
  let before = probe_50 ?? index.KeyRecord(values: [])
  assert int_at(before.values, 0) == 40, "DESC seek before first lands on 40"
  let after = index.seek(desc_snap, 2, desc_keys, [value.SqlInt(0)], 1000)?
  assert after == null, "DESC seek past the last entry returns null"

  var nocase_overlay: Map[Bytes] = {}
  nocase_overlay["2"] = index_leaf_image(2, [text_pair("A", 1), text_pair("a", 2), text_pair("B", 3)])?
  let nocase_snap = make_snapshot(nocase_overlay, 2)
  let nocase_keys = [nocase_part(), binary_part()]
  let all = collect_records(nocase_snap, 2, nocase_keys, tree.Forward, 1000)?
  assert all.len() == 3, "NOCASE tree yields every entry"
  let by_prefix = index.seek(nocase_snap, 2, nocase_keys, [value.SqlText(bytes.from_text("a"))], 1000)?
  assert by_prefix != null, "NOCASE prefix seek matches case-insensitively"
  let first = by_prefix ?? index.KeyRecord(values: [])
  assert int_at(first.values, 1) == 1, "NOCASE prefix finds the first equal key"
  let by_full = index.seek(nocase_snap, 2, nocase_keys, [value.SqlText(bytes.from_text("a")), value.SqlInt(2)], 1000)?
  assert by_full != null, "NOCASE full seek uses the tie-breaker"
  let second = by_full ?? index.KeyRecord(values: [])
  assert int_at(second.values, 1) == 2, "NOCASE full seek lands on the second equal key"
}

pure repeat_x(count: Int) -> Str {
  match "x".repeat(count) {
    Ok(text) => text
    Err(_) => ""
  }
}

proc overflow_tree() -> Result[Map[Bytes], failure.DbError] {
  let long_text = repeat_x(500)
  let full_record = record.encode([value.SqlText(bytes.from_text(long_text))])?
  let local_len = page.index_local_length(512, full_record.len())?
  let local = full_record[..local_len]
  let remainder = full_record[local_len..]
  let overflow = page.encode_overflow_page(page.OverflowPage(next_page: 0, data: remainder), 3, 512, 512)?
  let cell: page.Cell = page.IndexLeaf(page.IndexLeafCell(payload_size: full_record.len(), local_payload: local, overflow_page: 3))
  let leaf = page.encode(page.PageContent(kind: page.LeafIndex, cells: [cell], right_child: null), 2, 512, 512, null)?
  var overlay: Map[Bytes] = {}
  overlay["2"] = leaf
  overlay["3"] = overflow
  Ok(overlay)
}

test index_overflow_payload_and_limit { |_|
  let snap = make_snapshot(overflow_tree()?, 3)
  let keys = [binary_part()]
  let records = collect_records(snap, 2, keys, tree.Forward, 2000)?
  assert records.len() == 1, "overflow index entry decodes"
  let ok = match records[0][0] {
    value.SqlText(text) => text.decode_lossy() == repeat_x(500),
    else => false,
  }
  assert ok, "overflow index key text round trips"
  let too_big = match collect_records(snap, 2, keys, tree.Forward, 100) {
    Err(failure.DbError.TooBig {..}) => true
    else => false
  }
  assert too_big, "index payload over max_payload fails TooBig"
}

test index_rejects_corrupt_structures_and_stops_early { |_|
  let keys = [binary_part()]

  var kind_overlay: Map[Bytes] = {}
  kind_overlay["2"] = page.encode(page.PageContent(kind: page.LeafTable, cells: [], right_child: null), 2, 512, 512, null)?
  let kind_snap = make_snapshot(kind_overlay, 2)
  assert corrupt_index(kind_snap, 2, keys, tree.Forward, 1000, 2), "a table page in an index tree is Corrupt naming the page"
  let kind_seek = match index.seek(kind_snap, 2, keys, [value.SqlInt(1)], 1000) {
    Err(failure.DbError.Corrupt {page: 2, ..}) => true
    else => false
  }
  assert kind_seek, "index seek rejects a table page in an index tree"

  var unsorted_overlay: Map[Bytes] = {}
  unsorted_overlay["2"] = index_leaf_image(2, [int_key(10), int_key(5)])?
  let unsorted_snap = make_snapshot(unsorted_overlay, 2)
  assert corrupt_index(unsorted_snap, 2, keys, tree.Forward, 1000, 2), "unsorted index keys are Corrupt"
  assert corrupt_index(unsorted_snap, 2, keys, tree.Backward, 1000, 2), "backward index scan validates ordering"

  var duplicate_overlay: Map[Bytes] = {}
  duplicate_overlay["2"] = index_leaf_image(2, [int_key(10), int_key(10)])?
  let duplicate_snap = make_snapshot(duplicate_overlay, 2)
  assert corrupt_index(duplicate_snap, 2, keys, tree.Forward, 1000, 2), "duplicate index keys are Corrupt"

  var short_overlay: Map[Bytes] = {}
  short_overlay["2"] = index_leaf_image(2, [int_key(10)])?
  let short_snap = make_snapshot(short_overlay, 2)
  let two_keys = [binary_part(), binary_part()]
  assert corrupt_index(short_snap, 2, two_keys, tree.Forward, 1000, 2), "a record shorter than the key parts is Corrupt"

  var bound_hi: Map[Bytes] = {}
  bound_hi["2"] = index_interior_image(2, [int_key(20)], [3], 4)?
  bound_hi["3"] = index_leaf_image(3, [int_key(10), int_key(25)])?
  bound_hi["4"] = index_leaf_image(4, [int_key(30)])?
  let bound_hi_snap = make_snapshot(bound_hi, 4)
  assert corrupt_index(bound_hi_snap, 2, keys, tree.Forward, 1000, 3), "an index key at or above its parent upper bound is Corrupt"

  var bound_lo: Map[Bytes] = {}
  bound_lo["2"] = index_interior_image(2, [int_key(10), int_key(30)], [3, 4], 5)?
  bound_lo["3"] = index_leaf_image(3, [int_key(5)])?
  bound_lo["4"] = index_leaf_image(4, [int_key(5)])?
  bound_lo["5"] = index_leaf_image(5, [int_key(40)])?
  let bound_lo_snap = make_snapshot(bound_lo, 5)
  assert corrupt_index(bound_lo_snap, 2, keys, tree.Forward, 1000, 4), "an index key at or below its parent lower bound is Corrupt"

  var unsorted_keys: Map[Bytes] = {}
  unsorted_keys["2"] = index_interior_image(2, [int_key(20), int_key(10)], [3, 4], 5)?
  unsorted_keys["3"] = index_leaf_image(3, [int_key(1)])?
  unsorted_keys["4"] = index_leaf_image(4, [int_key(15)])?
  unsorted_keys["5"] = index_leaf_image(5, [int_key(30)])?
  let unsorted_keys_snap = make_snapshot(unsorted_keys, 5)
  assert corrupt_index(unsorted_keys_snap, 2, keys, tree.Forward, 1000, 2), "unsorted interior index keys are Corrupt"

  var nested_bound: Map[Bytes] = {}
  nested_bound["2"] = index_interior_image(2, [int_key(10), int_key(30)], [3, 4], 5)?
  nested_bound["3"] = index_leaf_image(3, [int_key(5)])?
  nested_bound["4"] = index_interior_image(4, [int_key(5)], [6], 7)?
  nested_bound["5"] = index_leaf_image(5, [int_key(40)])?
  nested_bound["6"] = index_leaf_image(6, [int_key(15)])?
  nested_bound["7"] = index_leaf_image(7, [int_key(20)])?
  let nested_snap = make_snapshot(nested_bound, 7)
  assert corrupt_index(nested_snap, 2, keys, tree.Forward, 1000, 4), "an interior index key outside its parent bounds is Corrupt"

  var cycle_overlay: Map[Bytes] = {}
  cycle_overlay["2"] = index_interior_image(2, [], [], 3)?
  cycle_overlay["3"] = index_interior_image(3, [], [], 2)?
  let cycle_snap = make_snapshot(cycle_overlay, 3)
  assert corrupt_index(cycle_snap, 2, keys, tree.Forward, 1000, 2), "an index path cycle is Corrupt naming the revisited page"

  var depth_overlay: Map[Bytes] = {}
  var level = 2
  while level <= 21 {
    depth_overlay[f"{level}"] = index_interior_image(level, [], [], level + 1)?
    level += 1
  }
  depth_overlay["22"] = index_leaf_image(22, [int_key(1)])?
  let depth_snap = make_snapshot(depth_overlay, 22)
  assert corrupt_index(depth_snap, 2, keys, tree.Forward, 1000, 22), "index depth over 20 is Corrupt naming the page"
  let depth_seek = match index.seek(depth_snap, 2, keys, [value.SqlInt(1)], 1000) {
    Err(failure.DbError.Corrupt {page: 22, ..}) => true
    else => false
  }
  assert depth_seek, "index seek enforces the depth limit"

  let out_of_range = match index.seek(make_snapshot({}, 2), 99, keys, [value.SqlInt(1)], 1000) {
    Err(failure.DbError.Corrupt {page: 99, ..}) => true
    else => false
  }
  assert out_of_range, "index seek rejects an out-of-range root"

  var early_overlay: Map[Bytes] = {}
  early_overlay["3"] = index_leaf_image(3, [int_key(1), int_key(5)])?
  early_overlay["2"] = index_interior_image(2, [int_key(10)], [3], 99)?
  let early_snap = make_snapshot(early_overlay, 4)
  var seen: List[Int] = []
  for entry in index.scan(early_snap, 2, keys, tree.Forward, 1000) {
    match entry.values[0] {
      value.SqlInt(number) => seen += [number]
      else => {}
    }
    if seen.len() == 1 { break }
  }
  assert seen == [1], "index stream yields the first entry before reading the bad right child"
  let full = collect_records(early_snap, 2, keys, tree.Forward, 1000)
  let corrupt = match full {
    Err(failure.DbError.Corrupt {page: 99, ..}) => true
    else => false
  }
  assert corrupt, "a full index scan reaches the out-of-range right child and fails Corrupt naming it"
}

test index_large_leaf_seek_binary_search { |_|
  var records: List[List[value.Value]] = []
  var n = 0
  while n < 20 {
    records += [int_key(n * 2 + 1)]
    n += 1
  }
  var overlay: Map[Bytes] = {}
  overlay["2"] = index_leaf_image(2, records)?
  let snap = make_snapshot(overlay, 2)
  let keys = [binary_part()]
  let found = index.seek(snap, 2, keys, [value.SqlInt(20)], 1000)?
  assert found != null, "large leaf seek finds the next entry"
  let entry = found ?? index.KeyRecord(values: [])
  assert int_at(entry.values, 0) == 21, "large leaf seek binary search lands on 21"
  let first = index.seek(snap, 2, keys, [value.SqlNull], 1000)?
  assert first != null, "large leaf seek before first finds an entry"
  let first_entry = first ?? index.KeyRecord(values: [])
  assert int_at(first_entry.values, 0) == 1, "large leaf seek before first lands on 1"
  let last = index.seek(snap, 2, keys, [value.SqlInt(39)], 1000)?
  assert last != null, "large leaf seek exact last finds it"
  let last_entry = last ?? index.KeyRecord(values: [])
  assert int_at(last_entry.values, 0) == 39, "large leaf seek exact last lands on 39"
  let after = index.seek(snap, 2, keys, [value.SqlInt(41)], 1000)?
  assert after == null, "large leaf seek after last returns null"
}
