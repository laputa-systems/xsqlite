use src.contracts.failure
use src.contracts.page as cpage
use src.storage.codec.page as page
use src.storage.tree.payload
use src.storage.tree.table
use src.storage.tree.types as tree

type Entry = {rowid: Int, payload: Bytes}
type OverflowRow = {rowid: Int, payload: Bytes, overflow_page: Int}

pure small(values: List[Int]) -> Bytes {
  bytes.from_ints(values) ?? bytes.from_text("")
}

pure min_int() -> Int {
  -9223372036854775807 - 1
}

pure pattern(length: Int, seed: Int) -> Bytes {
  var out: List[Int] = []
  for i in range(length) {
    out += [(seed + i * 7) % 251]
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}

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

pure leaf_cells(entries: List[Entry]) -> List[page.Cell] {
  var cells: List[page.Cell] = []
  for entry in entries {
    cells += [page.TableLeaf(page.TableLeafCell(rowid: entry.rowid, payload_size: entry.payload.len(), local_payload: entry.payload, overflow_page: null))]
  }
  cells
}

pure leaf_image(page_number: Int, entries: List[Entry]) -> Result[Bytes, failure.DbError] {
  page.encode(page.PageContent(kind: page.LeafTable, cells: leaf_cells(entries), right_child: null), page_number, 512, 512, null)
}

pure interior_image(page_number: Int, keys: List[Int], children: List[Int], right: Int) -> Result[Bytes, failure.DbError] {
  var cells: List[page.Cell] = []
  for i in range(keys.len()) {
    cells += [page.TableInterior(page.TableInteriorCell(left_child: children[i], key: keys[i]))]
  }
  page.encode(page.PageContent(kind: page.InteriorTable, cells: cells, right_child: right), page_number, 512, 512, null)
}

pure basic_tree() -> Result[Map[Bytes], failure.DbError] {
  var overlay: Map[Bytes] = {}
  let second = leaf_image(4, [Entry(rowid: 11, payload: small([2, 11])), Entry(rowid: 20, payload: small([2, 20]))])?
  let third = leaf_image(5, [Entry(rowid: 21, payload: small([2, 21])), Entry(rowid: 30, payload: small([2, 30]))])?
  let fourth = leaf_image(6, [Entry(rowid: 31, payload: small([2, 31])), Entry(rowid: 9223372036854775807, payload: small([2, 1]))])?
  let middle_cells: List[page.Cell] = [
    page.TableLeaf(page.TableLeafCell(rowid: min_int(), payload_size: 2, local_payload: small([2, 9]), overflow_page: null)),
    page.TableLeaf(page.TableLeafCell(rowid: -5, payload_size: 2, local_payload: small([2, 10]), overflow_page: null)),
    page.TableLeaf(page.TableLeafCell(rowid: 10, payload_size: 508, local_payload: pattern(39, 3), overflow_page: 7)),
  ]
  let middle = page.encode(page.PageContent(kind: page.LeafTable, cells: middle_cells, right_child: null), 3, 512, 512, null)?
  let root = interior_image(2, [10, 20, 30], [3, 4, 5], 6)?
  let overflow = page.encode_overflow_page(page.OverflowPage(next_page: 0, data: pattern(508, 77)), 7, 512, 512)?
  overlay["2"] = root
  overlay["3"] = middle
  overlay["4"] = second
  overlay["5"] = third
  overlay["6"] = fourth
  overlay["7"] = overflow
  Ok(overlay)
}

proc collect(rows_stream: Stream[table.TableRow]) -> Result[List[table.TableRow]] {
  var rows: List[table.TableRow] = []
  for row in rows_stream {
    rows += [row]
  }
  Ok(rows)
}

proc collect_rowids(snapshot: cpage.Snapshot, root: Int, direction: tree.Direction, start: Int?, max_payload: Int) -> Result[List[Int]] {
  var ids: List[Int] = []
  for row in table.scan(snapshot, root, direction, start, max_payload) {
    ids += [row.rowid]
  }
  Ok(ids)
}

test table_scans_forward_and_backward { |_|
  let overlay = basic_tree()?
  let snap = make_snapshot(overlay, 7)
  let forward = collect(table.scan(snap, 2, tree.Forward, null, 1000))?
  let expected = [min_int(), -5, 10, 11, 20, 21, 30, 31, 9223372036854775807]
  assert forward.len() == expected.len(), "forward yields every row"
  for i in range(expected.len()) {
    assert forward[i].rowid == expected[i], f"forward rowid {i}"
  }
  let overflow_payload = bytes.concat([pattern(39, 3), pattern(469, 77)])
  assert (forward[2].record?) == overflow_payload, "table stream assembles overflow payloads"
  let backward = collect(table.scan(snap, 2, tree.Backward, null, 1000))?
  assert backward.len() == expected.len(), "backward yields every row"
  for i in range(expected.len()) {
    assert backward[i].rowid == expected[expected.len() - 1 - i], f"backward rowid {i}"
  }
  assert (collect_rowids(snap, 2, tree.Forward, 20, 1000)?) == [20, 21, 30, 31, 9223372036854775807], "forward starts inclusively at a rowid"
  assert (collect_rowids(snap, 2, tree.Forward, 15, 1000)?) == [20, 21, 30, 31, 9223372036854775807], "forward start in a gap finds the next row"
  assert (collect_rowids(snap, 2, tree.Forward, -1000, 1000)?).len() == 8, "forward start below most rows skips only smaller ones"
  assert (collect_rowids(snap, 2, tree.Forward, min_int(), 1000)?).len() == 9, "forward start at the minimum yields all rows"
  assert (collect_rowids(snap, 2, tree.Forward, 1000, 1000)?) == [9223372036854775807], "forward start above other rows finds the maximum row"
  assert (collect_rowids(snap, 2, tree.Backward, 20, 1000)?) == [20, 11, 10, -5, min_int()], "backward starts inclusively at a rowid"
  assert (collect_rowids(snap, 2, tree.Backward, 15, 1000)?) == [11, 10, -5, min_int()], "backward start in a gap finds the previous row"
  assert (collect_rowids(snap, 2, tree.Backward, 1000, 1000)?).len() == 8, "backward start above most rows skips only larger ones"
  assert (collect_rowids(snap, 2, tree.Backward, -1000, 1000)?) == [min_int()], "backward start below most rows stops at the minimum"
  let too_big = match table.seek(snap, 2, 10, 100) {
    Err(failure.DbError.TooBig {..}) => true
    else => false
  }
  assert too_big, "payload over max_payload propagates TooBig"
}

test table_seek_finds_exact_rowids { |_|
  let overlay = basic_tree()?
  let snap = make_snapshot(overlay, 7)
  for target in [min_int(), -5, 10, 11, 20, 21, 30, 31, 9223372036854775807] {
    let row = table.seek(snap, 2, target, 1000)?
    assert row != null, f"seek finds {target}"
    let found = row ?? table.TableRow(rowid: 0, record: bytes.zero(0)?)
    assert found.rowid == target, f"seek returns rowid {target}"
  }
  for missing in [-1000, -6, 0, 12, 29, 32, 1000] {
    let row = table.seek(snap, 2, missing, 1000)?
    assert row == null, f"seek misses {missing}"
  }
  let overflow_payload = bytes.concat([pattern(39, 3), pattern(469, 77)])
  let found = table.seek(snap, 2, 10, 1000)?
  assert found != null, "seek finds the overflow row"
  let row = found ?? table.TableRow(rowid: 0, record: bytes.zero(0)?)
  assert row.record == overflow_payload, "seek assembles the overflow payload"
}

test table_early_stop_does_not_read_further { |_|
  var overlay: Map[Bytes] = {}
  overlay["3"] = leaf_image(3, [Entry(rowid: 5, payload: small([2, 9]))])?
  overlay["2"] = interior_image(2, [10], [3], 99)?
  let snap = make_snapshot(overlay, 4)
  var got: List[Int] = []
  for row in table.scan(snap, 2, tree.Forward, null, 1000) {
    got += [row.rowid]
    if got.len() == 1 { break }
  }
  assert got == [5], "first row is yielded before reading the bad right child"
  let outcome = collect_rowids(snap, 2, tree.Forward, null, 1000)
  let corrupt = match outcome {
    Err(failure.DbError.Corrupt {page: 99, ..}) => true
    else => false
  }
  assert corrupt, "a full scan reaches the out-of-range right child and fails Corrupt naming it"
}

proc corrupt_scan(snapshot: cpage.Snapshot, root: Int, direction: tree.Direction, start: Int?, max_payload: Int, page_number: Int) -> Bool {
  let outcome = collect_rowids(snapshot, root, direction, start, max_payload)
  match outcome {
    Err(failure.DbError.Corrupt {page, ..}) => page == page_number
    else => false
  }
}

test table_rejects_corrupt_structures { |_|
  var kind_overlay: Map[Bytes] = {}
  kind_overlay["2"] = page.encode(page.PageContent(kind: page.LeafIndex, cells: [], right_child: null), 2, 512, 512, null)?
  let kind_snap = make_snapshot(kind_overlay, 2)
  assert corrupt_scan(kind_snap, 2, tree.Forward, null, 1000, 2), "an index page in a table tree is Corrupt naming the page"
  let kind_seek = match table.seek(kind_snap, 2, 1, 1000) {
    Err(failure.DbError.Corrupt {page: 2, ..}) => true
    else => false
  }
  assert kind_seek, "seek rejects an index page in a table tree"

  var unsorted_overlay: Map[Bytes] = {}
  unsorted_overlay["2"] = leaf_image(2, [Entry(rowid: 5, payload: small([2, 9])), Entry(rowid: 3, payload: small([2, 8]))])?
  let unsorted_snap = make_snapshot(unsorted_overlay, 2)
  assert corrupt_scan(unsorted_snap, 2, tree.Forward, null, 1000, 2), "unsorted leaf rowids are Corrupt"
  assert corrupt_scan(unsorted_snap, 2, tree.Backward, null, 1000, 2), "backward scan also validates leaf ordering"

  var duplicate_overlay: Map[Bytes] = {}
  duplicate_overlay["2"] = leaf_image(2, [Entry(rowid: 5, payload: small([2, 9])), Entry(rowid: 5, payload: small([2, 8]))])?
  let duplicate_snap = make_snapshot(duplicate_overlay, 2)
  assert corrupt_scan(duplicate_snap, 2, tree.Forward, null, 1000, 2), "duplicate rowids are Corrupt"

  var bound_hi: Map[Bytes] = {}
  bound_hi["2"] = interior_image(2, [10], [3], 4)?
  bound_hi["3"] = leaf_image(3, [Entry(rowid: 1, payload: small([2, 9])), Entry(rowid: 12, payload: small([2, 8]))])?
  bound_hi["4"] = leaf_image(4, [Entry(rowid: 20, payload: small([2, 7]))])?
  let bound_hi_snap = make_snapshot(bound_hi, 4)
  assert corrupt_scan(bound_hi_snap, 2, tree.Forward, null, 1000, 3), "a leaf rowid above its parent upper bound is Corrupt"

  var bound_lo: Map[Bytes] = {}
  bound_lo["2"] = interior_image(2, [10, 30], [3, 4], 5)?
  bound_lo["3"] = leaf_image(3, [Entry(rowid: 5, payload: small([2, 9]))])?
  bound_lo["4"] = leaf_image(4, [Entry(rowid: 5, payload: small([2, 8]))])?
  bound_lo["5"] = leaf_image(5, [Entry(rowid: 40, payload: small([2, 7]))])?
  let bound_lo_snap = make_snapshot(bound_lo, 5)
  assert corrupt_scan(bound_lo_snap, 2, tree.Forward, null, 1000, 4), "a leaf rowid below its parent lower bound is Corrupt"

  var unsorted_keys: Map[Bytes] = {}
  unsorted_keys["2"] = interior_image(2, [20, 10], [3, 4], 5)?
  unsorted_keys["3"] = leaf_image(3, [Entry(rowid: 1, payload: small([2, 9]))])?
  unsorted_keys["4"] = leaf_image(4, [Entry(rowid: 15, payload: small([2, 8]))])?
  unsorted_keys["5"] = leaf_image(5, [Entry(rowid: 30, payload: small([2, 7]))])?
  let unsorted_keys_snap = make_snapshot(unsorted_keys, 5)
  assert corrupt_scan(unsorted_keys_snap, 2, tree.Forward, null, 1000, 2), "unsorted interior keys are Corrupt"

  var nested_bound: Map[Bytes] = {}
  nested_bound["2"] = interior_image(2, [10, 30], [3, 4], 5)?
  nested_bound["3"] = leaf_image(3, [Entry(rowid: 5, payload: small([2, 9]))])?
  nested_bound["4"] = interior_image(4, [8], [6], 7)?
  nested_bound["5"] = leaf_image(5, [Entry(rowid: 40, payload: small([2, 7]))])?
  nested_bound["6"] = leaf_image(6, [Entry(rowid: 11, payload: small([2, 6]))])?
  nested_bound["7"] = leaf_image(7, [Entry(rowid: 20, payload: small([2, 5]))])?
  let nested_snap = make_snapshot(nested_bound, 7)
  assert corrupt_scan(nested_snap, 2, tree.Forward, null, 1000, 4), "an interior key outside its parent bounds is Corrupt"

  var cycle_overlay: Map[Bytes] = {}
  cycle_overlay["2"] = interior_image(2, [], [], 3)?
  cycle_overlay["3"] = interior_image(3, [], [], 2)?
  let cycle_snap = make_snapshot(cycle_overlay, 3)
  assert corrupt_scan(cycle_snap, 2, tree.Forward, null, 1000, 2), "a path cycle is Corrupt naming the revisited page"

  var depth_overlay: Map[Bytes] = {}
  var level = 2
  while level <= 21 {
    depth_overlay[f"{level}"] = interior_image(level, [], [], level + 1)?
    level += 1
  }
  depth_overlay["22"] = leaf_image(22, [Entry(rowid: 5, payload: small([2, 9]))])?
  let depth_snap = make_snapshot(depth_overlay, 22)
  assert corrupt_scan(depth_snap, 2, tree.Forward, null, 1000, 22), "depth over 20 is Corrupt naming the page"
  let depth_seek = match table.seek(depth_snap, 2, 5, 1000) {
    Err(failure.DbError.Corrupt {page: 22, ..}) => true
    else => false
  }
  assert depth_seek, "seek also enforces the depth limit"

  let out_of_range_seek = match table.seek(make_snapshot({}, 2), 99, 5, 1000) {
    Err(failure.DbError.Corrupt {page: 99, ..}) => true
    else => false
  }
  assert out_of_range_seek, "seek rejects a root outside the snapshot"
}
