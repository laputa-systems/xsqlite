use src.contracts.failure
use src.storage.codec.page
use src.storage.codec.record
use src.contracts.value

test page_hand_leaf_table { |_|
  let prefix = bytes_from_hex("0d0000000101fc0001fc")
  let cell = bytes.from_ints([2, 1, 2, 9])?
  let image = bytes.concat([prefix, bytes.zero(498)?, cell])
  assert image.len() == 512, "hand page is 512 bytes"
  let decoded = page.decode(image, 2, 512)?
  let kind_ok = match decoded.kind {
    page.LeafTable => true
    else => false
  }
  assert kind_ok, "kind is leaf table"
  assert decoded.right_child == null, "leaf page has no right child"
  assert decoded.cells.len() == 1, "page has one cell"
  assert decoded.freeblocks.len() == 0, "page has no freeblocks"
  assert decoded.fragments == 0, "page has no fragments"
  assert decoded.content_offset == 508, "content starts at 508"
  match decoded.cells[0] {
    page.TableLeaf(cell_value) => {
      assert cell_value.rowid == 1, "rowid is one"
      assert cell_value.payload_size == 2, "payload size is two"
      assert cell_value.local_payload.hex() == "0209", "local payload is the record"
      assert cell_value.overflow_page == null, "no overflow page"
    }
    else => { assert false, "expected table leaf cell" }
  }
  let content = page.PageContent(kind: page.LeafTable, cells: decoded.cells, right_child: null)
  let encoded = page.encode(content, 2, 512, 512, null)?
  assert encoded.hex() == image.hex(), "encoder reproduces the hand page"
}

test page_hand_interior_and_index { |_|
  var interior_octets = blanks(512)
  interior_octets[0] = 5
  interior_octets[4] = 1
  interior_octets[5] = 1
  interior_octets[6] = 251
  interior_octets[11] = 4
  interior_octets[12] = 1
  interior_octets[13] = 251
  interior_octets[507] = 0
  interior_octets[508] = 0
  interior_octets[509] = 0
  interior_octets[510] = 3
  interior_octets[511] = 10
  let interior_image = bytes_of(interior_octets)
  let interior = page.decode(interior_image, 2, 512)?
  let interior_ok = match interior.kind {
    page.InteriorTable => true
    else => false
  }
  assert interior_ok, "kind is interior table"
  assert interior.right_child == 4, "right child is four"
  match interior.cells[0] {
    page.TableInterior(cell_value) => {
      assert cell_value.left_child == 3, "left child is three"
      assert cell_value.key == 10, "key is ten"
    }
    else => { assert false, "expected table interior cell" }
  }
  let interior_encoded = page.encode(page.PageContent(kind: page.InteriorTable, cells: interior.cells, right_child: 4), 2, 512, 512, null)?
  assert interior_encoded.hex() == interior_image.hex(), "interior table encoder reproduces the hand page"
  assert page.encode(page.PageContent(kind: page.InteriorTable, cells: interior.cells, right_child: 0), 2, 512, 512, null) is Err(_), "interior page with zero right child fails encoding"
  assert page.encode(page.PageContent(kind: page.InteriorTable, cells: interior.cells, right_child: null), 2, 512, 512, null) is Err(_), "interior page without right child fails encoding"
  var index_octets = blanks(512)
  index_octets[0] = 10
  index_octets[4] = 1
  index_octets[5] = 1
  index_octets[6] = 251
  index_octets[8] = 1
  index_octets[9] = 251
  index_octets[507] = 4
  index_octets[508] = 3
  index_octets[509] = 9
  index_octets[510] = 15
  index_octets[511] = 97
  let index_image = bytes_of(index_octets)
  let index_page = page.decode(index_image, 2, 512)?
  let index_ok = match index_page.kind {
    page.LeafIndex => true
    else => false
  }
  assert index_ok, "kind is leaf index"
  match index_page.cells[0] {
    page.IndexLeaf(cell_value) => {
      assert cell_value.payload_size == 4, "index payload size is four"
      assert cell_value.overflow_page == null, "index leaf has no overflow"
      let values = record.decode(cell_value.local_payload)?
      assert values.len() == 2, "index record has two values"
      match values[0] {
        value.SqlInt(number) => assert number == 1, "index key is one"
        else => assert false, "index key should be an integer"
      }
      match values[1] {
        value.SqlText(text) => assert text.hex() == "61", "index text is a"
        else => assert false, "index second value should be text"
      }
    }
    else => assert false, "expected index leaf cell"
  }
  let index_encoded = page.encode(page.PageContent(kind: page.LeafIndex, cells: index_page.cells, right_child: null), 2, 512, 512, null)?
  assert index_encoded.hex() == index_image.hex(), "index leaf encoder reproduces the hand page"
  var index_interior_octets = blanks(512)
  index_interior_octets[0] = 2
  index_interior_octets[4] = 1
  index_interior_octets[5] = 1
  index_interior_octets[6] = 249
  index_interior_octets[11] = 5
  index_interior_octets[12] = 1
  index_interior_octets[13] = 249
  index_interior_octets[505] = 0
  index_interior_octets[506] = 0
  index_interior_octets[507] = 0
  index_interior_octets[508] = 6
  index_interior_octets[509] = 2
  index_interior_octets[510] = 2
  index_interior_octets[511] = 9
  let index_interior_image = bytes_of(index_interior_octets)
  let index_interior = page.decode(index_interior_image, 2, 512)?
  let index_interior_ok = match index_interior.kind {
    page.InteriorIndex => true
    else => false
  }
  assert index_interior_ok, "kind is interior index"
  assert index_interior.right_child == 5, "index interior right child is five"
  match index_interior.cells[0] {
    page.IndexInterior(cell_value) => {
      assert cell_value.left_child == 6, "index interior left child is six"
      assert cell_value.payload_size == 2, "index interior payload size is two"
      assert cell_value.local_payload.hex() == "0209", "index interior payload is the record"
    }
    else => assert false, "expected index interior cell"
  }
  let index_interior_encoded = page.encode(page.PageContent(kind: page.InteriorIndex, cells: index_interior.cells, right_child: 5), 2, 512, 512, null)?
  assert index_interior_encoded.hex() == index_interior_image.hex(), "index interior encoder reproduces the hand page"
}

test page_freeblocks_and_fragments { |_|
  var octets = blanks(512)
  octets[0] = 13
  octets[1] = 1
  octets[2] = 224
  octets[4] = 1
  octets[5] = 1
  octets[6] = 222
  octets[7] = 2
  octets[8] = 1
  octets[9] = 252
  octets[480] = 0
  octets[481] = 0
  octets[482] = 0
  octets[483] = 28
  octets[508] = 2
  octets[509] = 1
  octets[510] = 2
  octets[511] = 9
  let image = bytes_of(octets)
  let decoded = page.decode(image, 2, 512)?
  assert decoded.content_offset == 478, "content offset covers freeblock and fragment"
  assert decoded.freeblocks.len() == 1, "one freeblock"
  assert decoded.freeblocks[0].offset == 480, "freeblock offset is 480"
  assert decoded.freeblocks[0].size == 28, "freeblock size is 28"
  assert decoded.fragments == 2, "fragment count is two"
  assert decoded.cells.len() == 1, "one cell survives"
  let compacted = page.encode(page.PageContent(kind: page.LeafTable, cells: decoded.cells, right_child: null), 2, 512, 512, null)?
  let redecoded = page.decode(compacted, 2, 512)?
  assert redecoded.cells.len() == 1 and redecoded.freeblocks.len() == 0 and redecoded.fragments == 0, "encoding compacts freeblocks and fragments"
}

test page_overflow_thresholds { |_|
  assert (page.table_leaf_local_length(512, 477)?) == 477, "table payload at max local stays local"
  assert (page.table_leaf_local_length(512, 478)?) == 39, "table payload over max local uses min local"
  assert (page.table_leaf_local_length(512, 549)?) == 41, "table payload surplus local size"
  assert (page.table_leaf_local_length(4096, 4061)?) == 4061, "large page table max local"
  assert (page.table_leaf_local_length(4096, 4062)?) == 489, "large page table min local"
  assert (page.index_local_length(512, 102)?) == 102, "index payload at max local stays local"
  assert (page.index_local_length(512, 103)?) == 39, "index payload over max local uses min local"
  assert (page.index_local_length(512, 547)?) == 39, "index payload surplus local size"
  assert (page.index_local_length(4096, 1002)?) == 1002, "large page index max local"
  assert (page.index_local_length(4096, 1003)?) == 489, "large page index min local"
  assert page.table_leaf_local_length(479, 10) is Err(_), "usable size below 480 fails"
  assert page.index_local_length(512, -1) is Err(_), "negative payload fails"
}

test page_overflow_cells_round_trip { |_|
  let local = bytes.from_ints(octets_sequence(39))?
  let table_cell: page.Cell = page.TableLeaf(page.TableLeafCell(rowid: 77, payload_size: 547, local_payload: local, overflow_page: 42))
  let table_page = page.PageContent(kind: page.LeafTable, cells: [table_cell], right_child: null)
  let table_image = page.encode(table_page, 2, 512, 512, null)?
  let table_decoded = page.decode(table_image, 2, 512)?
  match table_decoded.cells[0] {
    page.TableLeaf(cell_value) => {
      assert cell_value.payload_size == 547, "table spilled payload size survives"
      assert cell_value.local_payload == local, "table local payload survives"
      assert cell_value.overflow_page == 42, "table overflow link survives"
    }
    else => assert false, "expected spilled table leaf cell"
  }
  let index_cell: page.Cell = page.IndexLeaf(page.IndexLeafCell(payload_size: 200, local_payload: local, overflow_page: 43))
  let index_page = page.PageContent(kind: page.LeafIndex, cells: [index_cell], right_child: null)
  let index_image = page.encode(index_page, 2, 512, 512, null)?
  let index_decoded = page.decode(index_image, 2, 512)?
  match index_decoded.cells[0] {
    page.IndexLeaf(cell_value) => {
      assert cell_value.payload_size == 200, "index spilled payload size survives"
      assert cell_value.local_payload == local, "index local payload survives"
      assert cell_value.overflow_page == 43, "index overflow link survives"
    }
    else => assert false, "expected spilled index leaf cell"
  }
  let missing_overflow: page.Cell = page.TableLeaf(page.TableLeafCell(rowid: 1, payload_size: 547, local_payload: local, overflow_page: null))
  assert page.encode(page.PageContent(kind: page.LeafTable, cells: [missing_overflow], right_child: null), 2, 512, 512, null) is Err(_), "spilled cell without overflow link fails"
  let wrong_local: page.Cell = page.TableLeaf(page.TableLeafCell(rowid: 1, payload_size: 547, local_payload: bytes.from_text("short"), overflow_page: 42))
  assert page.encode(page.PageContent(kind: page.LeafTable, cells: [wrong_local], right_child: null), 2, 512, 512, null) is Err(_), "wrong local payload length fails"
}

test page_first_page_offset_and_lock_byte { |_|
  let hand_prefix = bytes_from_hex("0d0000000101fc0001fc")
  let cell = bytes.from_ints([2, 1, 2, 9])?
  let header_prefix = bytes.zero(100)?
  let page_one_image = page.encode(page.PageContent(kind: page.LeafTable, cells: [
    page.TableLeaf(page.TableLeafCell(rowid: 1, payload_size: 2, local_payload: bytes.from_ints([2, 9])?, overflow_page: null)),
  ], right_child: null), 1, 512, 512, header_prefix)?
  assert page.header_offset(1) == 100, "page one header offset is 100"
  assert page.header_offset(2) == 0, "other pages start at zero"
  let decoded_page_one = page.decode(page_one_image, 1, 512)?
  assert decoded_page_one.cells.len() == 1, "page one decodes with its header offset"
  assert (page.encode(page.PageContent(kind: page.LeafTable, cells: decoded_page_one.cells, right_child: null), 1, 512, 512, null) is Err(_)), "page one encoding requires a header prefix"
  assert (page.encode(page.PageContent(kind: page.LeafTable, cells: decoded_page_one.cells, right_child: null), 2, 512, 512, header_prefix) is Err(_)), "non-page-one rejects a header prefix"
  assert (page.lock_byte_page(512)?) == 2097153, "lock-byte page for 512"
  assert (page.lock_byte_page(1024)?) == 1048577, "lock-byte page for 1024"
  assert (page.lock_byte_page(4096)?) == 262145, "lock-byte page for 4096"
  assert (page.lock_byte_page(65536)?) == 16385, "lock-byte page for 65536"
  assert page.is_lock_byte_page(262145, 4096), "lock-byte predicate"
  assert !page.is_lock_byte_page(262144, 4096), "neighbor is not lock-byte"
  assert page.lock_byte_page(513) is Err(_), "invalid page size fails lock-byte calculation"
  let hand_image = bytes.concat([hand_prefix, bytes.zero(498)?, cell])
  let lock_result = page.decode(hand_image, 2097153, 512)
  let lock_unsupported = match lock_result {
    Err(failure.DbError.Unsupported {..}) => true
    else => false
  }
  assert lock_unsupported, "decoding the lock-byte page is Unsupported"
  let lock_encode = page.encode(page.PageContent(kind: page.LeafTable, cells: [], right_child: null), 2097153, 512, 512, null)
  let lock_encode_unsupported = match lock_encode {
    Err(failure.DbError.Unsupported {..}) => true
    else => false
  }
  assert lock_encode_unsupported, "encoding the lock-byte page is Unsupported"
}

test page_random_round_trips { |_|
  var state = 2024
  for sample in range(60) {
    state = next_state(state)
    let kind_choice = state % 4
    let page_number = if sample == 0 { 1 } else { 2 + state % 20 }
    var cells: List[page.Cell] = []
    let cell_count = 1 + state % 5
    for i in range(cell_count) {
      state = next_state(state)
      let payload_len = state % 40
      let payload = random_bytes(payload_len, state)
      state = next_state(state)
      if kind_choice == 0 {
        let rowid = (state % 200) - 100
        cells += [page.TableLeaf(page.TableLeafCell(rowid: rowid, payload_size: payload_len, local_payload: payload, overflow_page: null))]
      } else if kind_choice == 1 {
        var left = 2 + state % 30
        if left == page_number { left += 1 }
        cells += [page.TableInterior(page.TableInteriorCell(left_child: left, key: state - 100))]
      } else if kind_choice == 2 {
        cells += [page.IndexLeaf(page.IndexLeafCell(payload_size: payload_len, local_payload: payload, overflow_page: null))]
      } else {
        var left = 2 + state % 30
        if left == page_number { left += 1 }
        cells += [page.IndexInterior(page.IndexInteriorCell(left_child: left, payload_size: payload_len, local_payload: payload, overflow_page: null))]
      }
    }
    let kind: page.PageKind = if kind_choice == 0 {
      page.LeafTable
    } else if kind_choice == 1 {
      page.InteriorTable
    } else if kind_choice == 2 {
      page.LeafIndex
    } else {
      page.InteriorIndex
    }
    var right_child: Int? = null
    if kind_choice == 1 or kind_choice == 3 {
      state = next_state(state)
      var right = 2 + state % 30
      if right == page_number { right += 1 }
      right_child = right
    }
    let prefix = if page_number == 1 { bytes.zero(100)? } else { null }
    let content = page.PageContent(kind: kind, cells: cells, right_child: right_child)
    let image = page.encode(content, page_number, 512, 512, prefix)?
    let decoded = page.decode(image, page_number, 512)?
    let reencoded = page.encode(page.PageContent(kind: decoded.kind, cells: decoded.cells, right_child: decoded.right_child), page_number, 512, 512, prefix)?
    assert reencoded == image, f"generated page {sample} re-encodes identically"
    assert decoded.freeblocks.len() == 0 and decoded.fragments == 0, "fresh page has no freeblocks or fragments"
  }
}

test page_truncations_and_corruptions { |_|
  let prefix = bytes_from_hex("0d0000000101fc0001fc")
  let cell = bytes.from_ints([2, 1, 2, 9])?
  let hand_image = bytes.concat([prefix, bytes.zero(498)?, cell])
  for n in range(hand_image.len()) {
    assert page.decode(hand_image[..n], 2, 512) is Err(_), f"page prefix {n} must fail"
  }
  let encoded_1024 = page.encode(page.PageContent(kind: page.LeafTable, cells: [
    page.TableLeaf(page.TableLeafCell(rowid: 5, payload_size: 2, local_payload: bytes.from_ints([2, 9])?, overflow_page: null)),
  ], right_child: null), 2, 1024, 1024, null)?
  for n in range(encoded_1024.len()) {
    assert page.decode(encoded_1024[..n], 2, 1024) is Err(_), f"1024 page prefix {n} must fail"
  }
  let base = [byte for byte in hand_image]
  for i in range(base.len()) {
    for replacement in [0, 1, 127, 128, 254, 255] {
      var mutated: List[Int] = []
      for j in range(base.len()) {
        if j == i {
          mutated += [replacement]
        } else {
          mutated += [base[j]]
        }
      }
      let buffer = bytes.from_ints(mutated) ?? bytes.from_text("")
      let outcome = match page.decode(buffer, 2, 512) {
        Ok(decoded) => decoded.cells.len()
        Err(_) => -1
      }
      assert outcome >= -1, "a corrupted page yields a value or a typed failure"
    }
  }
}

test page_rejects_corrupt_structures { |_|
  let prefix = bytes_from_hex("0d0000000101fc0001fc")
  let cell = bytes.from_ints([2, 1, 2, 9])?
  let hand_image = bytes.concat([prefix, bytes.zero(498)?, cell])
  assert page.decode(hand_image, 2, 512)?.cells.len() == 1, "baseline hand page is valid"
  assert page.decode(hand_image, 2, 479) is Err(_), "usable size below 480 fails"
  assert page.decode(hand_image, 2, 513) is Err(_), "usable size above page size fails"
  let bad_type = patched(hand_image, 0, [9])
  assert page.decode(bad_type, 2, 512) is Err(_), "unknown page type fails"
  let bad_count = patched(hand_image, 3, [255])
  assert page.decode(bad_count, 2, 512) is Err(_), "cell count exceeding pointer array fails"
  let bad_content = patched(hand_image, 5, [0, 8])
  assert page.decode(bad_content, 2, 512) is Err(_), "content start inside pointer array fails"
  let bad_fragments = patched(hand_image, 7, [61])
  assert page.decode(bad_fragments, 2, 512) is Err(_), "fragments above 60 fail"
  let bad_pointer = patched(hand_image, 8, [0, 100])
  assert page.decode(bad_pointer, 2, 512) is Err(_), "cell pointer outside content area fails"
  var loop_octets = blanks(512)
  loop_octets[0] = 13
  loop_octets[2] = 244
  loop_octets[4] = 1
  loop_octets[6] = 244
  loop_octets[8] = 1
  loop_octets[9] = 244
  loop_octets[244] = 0
  loop_octets[245] = 244
  loop_octets[246] = 0
  loop_octets[247] = 4
  loop_octets[500] = 0
  loop_octets[501] = 0
  assert page.decode(bytes_of(loop_octets), 2, 512) is Err(_), "self-referential freeblock chain fails"
  var overlap_octets = blanks(512)
  overlap_octets[0] = 13
  overlap_octets[1] = 1
  overlap_octets[2] = 244
  overlap_octets[4] = 1
  overlap_octets[5] = 1
  overlap_octets[6] = 244
  overlap_octets[8] = 1
  overlap_octets[9] = 252
  overlap_octets[500] = 0
  overlap_octets[501] = 0
  overlap_octets[502] = 0
  overlap_octets[503] = 12
  overlap_octets[508] = 2
  overlap_octets[509] = 1
  overlap_octets[510] = 2
  overlap_octets[511] = 9
  assert page.decode(bytes_of(overlap_octets), 2, 512) is Err(_), "overlapping freeblock and cell fail"
}

test page_overflow_and_freelist_pages { |_|
  let overflow = page.OverflowPage(next_page: 5, data: bytes.from_ints([1, 2, 3])?)
  let overflow_image = page.encode_overflow_page(overflow, 2, 512, 512)?
  let decoded_overflow = page.decode_overflow_page(overflow_image, 2, 512)?
  assert decoded_overflow.next_page == 5, "overflow next page round trips"
  assert decoded_overflow.data.len() == 508, "overflow data spans usable size minus four"
  assert decoded_overflow.data[..3].hex() == "010203", "overflow payload bytes survive"
  let last_overflow = page.OverflowPage(next_page: 0, data: bytes.from_text(""))
  let last_image = page.encode_overflow_page(last_overflow, 2, 512, 512)?
  assert page.decode_overflow_page(last_image, 2, 512)?.next_page == 0, "end of overflow chain is zero"
  assert page.encode_overflow_page(page.OverflowPage(next_page: 2, data: bytes.from_text("")), 2, 512, 512) is Err(_), "overflow self link fails encoding"
  assert page.encode_overflow_page(page.OverflowPage(next_page: 2097153, data: bytes.from_text("")), 2, 512, 512) is Err(_), "overflow link to lock-byte page fails"
  assert page.encode_overflow_page(page.OverflowPage(next_page: 0, data: bytes.zero(509)?), 2, 512, 512) is Err(_), "overflow data too large fails"
  let self_overflow = patched(overflow_image, 0, [0, 0, 0, 2])
  assert page.decode_overflow_page(self_overflow, 2, 512) is Err(_), "overflow page self link fails decoding"
  let lock_overflow = patched(overflow_image, 0, [0, 32, 0, 1])
  assert page.decode_overflow_page(lock_overflow, 2, 512) is Err(_), "overflow page into lock-byte fails decoding"
  let trunk = page.FreelistTrunk(next_trunk: 0, leaves: [3, 4])
  let trunk_image = page.encode_freelist_trunk(trunk, 2, 512, 512)?
  let decoded_trunk = page.decode_freelist_trunk(trunk_image, 2, 512)?
  assert decoded_trunk.next_trunk == 0, "freelist trunk next link round trips"
  assert decoded_trunk.leaves.len() == 2 and decoded_trunk.leaves[0] == 3 and decoded_trunk.leaves[1] == 4, "freelist leaves round trip"
  let chained = page.FreelistTrunk(next_trunk: 7, leaves: [9, 10, 11])
  let chained_image = page.encode_freelist_trunk(chained, 2, 512, 512)?
  let decoded_chained = page.decode_freelist_trunk(chained_image, 2, 512)?
  assert decoded_chained.next_trunk == 7 and decoded_chained.leaves.len() == 3, "chained freelist trunk round trips"
  let bad_count = patched(patched(trunk_image, 4, [0, 0, 0, 127]), 2, [2])
  assert page.decode_freelist_trunk(bad_count, 2, 512) is Err(_), "freelist leaf count exceeding capacity fails"
  let zero_leaf = patched(trunk_image, 8, [0, 0, 0, 0])
  assert page.decode_freelist_trunk(zero_leaf, 2, 512) is Err(_), "zero freelist leaf fails"
  let self_leaf = patched(trunk_image, 8, [0, 0, 0, 2])
  assert page.decode_freelist_trunk(self_leaf, 2, 512) is Err(_), "freelist leaf equal to trunk fails"
  let lock_leaf = patched(trunk_image, 8, [0, 32, 0, 1])
  assert page.decode_freelist_trunk(lock_leaf, 2, 512) is Err(_), "freelist leaf at lock-byte page fails"
  let self_trunk = patched(trunk_image, 0, [0, 0, 0, 2])
  assert page.decode_freelist_trunk(self_trunk, 2, 512) is Err(_), "freelist trunk self link fails"
  assert page.encode_freelist_trunk(page.FreelistTrunk(next_trunk: 2, leaves: []), 2, 512, 512) is Err(_), "encoding freelist trunk self link fails"
  assert page.encode_freelist_trunk(page.FreelistTrunk(next_trunk: 0, leaves: [2]), 2, 512, 512) is Err(_), "encoding freelist leaf equal to trunk fails"
  var too_many: List[Int] = []
  for i in range(127) {
    too_many += [10 + i]
  }
  assert page.encode_freelist_trunk(page.FreelistTrunk(next_trunk: 0, leaves: too_many), 2, 512, 512) is Err(_), "freelist trunk exceeding capacity fails"
}

pure blanks(count: Int) -> List[Int] {
  var out: List[Int] = []
  for i in range(count) {
    out += [0]
  }
  out
}

pure bytes_of(values: List[Int]) -> Bytes {
  bytes.from_ints(values) ?? bytes.from_text("")
}

pure octets_sequence(count: Int) -> List[Int] {
  var out: List[Int] = []
  for i in range(count) {
    out += [i % 251]
  }
  out
}

pure random_bytes(count: Int, seed: Int) -> Bytes {
  var state = seed
  var out: List[Int] = []
  for i in range(count) {
    state = next_state(state)
    out += [state % 256]
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}

pure next_state(state: Int) -> Int {
  (state * 1103515245 + 12345) % 2147483648
}

pure bytes_from_hex(text: Str) -> Bytes {
  let raw = bytes.from_text(text)
  let n = raw.len()
  var out: List[Int] = []
  var i = 0
  while i + 1 < n {
    let high = hex_value(raw.byte_at(i) ?? 0)
    let low = hex_value(raw.byte_at(i + 1) ?? 0)
    out += [high * 16 + low]
    i += 2
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}

pure hex_value(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { byte - 48 } else if byte >= 97 and byte <= 102 { byte - 87 } else { byte - 55 }
}

pure patched(data: Bytes, offset: Int, replacement: List[Int]) -> Bytes {
  var out: List[Int] = []
  for i in range(data.len()) {
    if i >= offset and i < offset + replacement.len() {
      out += [replacement[i - offset]]
    } else {
      out += [data.byte_at(i) ?? 0]
    }
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}
