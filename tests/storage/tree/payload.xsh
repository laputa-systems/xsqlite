use src.contracts.failure
use src.contracts.page as cpage
use src.storage.codec.page as page
use src.storage.tree.payload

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

pure overflow_page(number: Int, next_page: Int, fill: Int) -> Result[Bytes, failure.DbError] {
  page.encode_overflow_page(page.OverflowPage(next_page: next_page, data: pattern(508, fill)), number, 512, 512)
}

pure raw_overflow_page(next_page: Int, fill: Int) -> Bytes {
  var out: List[Int] = [
    (next_page / 16777216) % 256,
    (next_page / 65536) % 256,
    (next_page / 256) % 256,
    next_page % 256,
  ]
  for byte in pattern(508, fill) {
    out += [byte]
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}

test payload_local_only_and_limits { |_|
  let snap = make_snapshot({}, 0)
  let local = pattern(5, 1)
  let same = payload.assemble_payload(snap, 7, 5, local, null, 100)?
  assert same == local, "a local payload is returned unchanged"
  let extra_link = match payload.assemble_payload(snap, 7, 5, local, 2, 100) {
    Err(failure.DbError.Corrupt {page: 7, ..}) => true
    else => false
  }
  assert extra_link, "a local-only payload with an overflow link is Corrupt"
  let too_big = match payload.assemble_payload(snap, 7, 200, bytes.zero(0)?, 2, 100) {
    Err(failure.DbError.TooBig {..}) => true
    else => false
  }
  assert too_big, "payload over max_payload fails TooBig before reading"
  let negative = match payload.assemble_payload(snap, 7, -1, bytes.zero(0)?, null, 100) {
    Err(failure.DbError.Corrupt {page: 7, ..}) => true
    else => false
  }
  assert negative, "negative payload size is Corrupt"
  let overlapping = match payload.assemble_payload(snap, 7, 3, local, null, 100) {
    Err(failure.DbError.Corrupt {page: 7, ..}) => true
    else => false
  }
  assert overlapping, "local payload longer than declared size is Corrupt"
  let missing = match payload.assemble_payload(snap, 7, 600, bytes.zero(0)?, null, 1000) {
    Err(failure.DbError.Corrupt {page: 7, ..}) => true
    else => false
  }
  assert missing, "a spilled payload without an overflow link is Corrupt"
  let bad_max = match payload.assemble_payload(snap, 7, 0, bytes.zero(0)?, null, -1) {
    Err(failure.DbError.Range {..}) => true
    else => false
  }
  assert bad_max, "a negative maximum payload size is a Range failure"
}

test payload_chain_round_trip { |_|
  var overlay: Map[Bytes] = {}
  overlay["2"] = overflow_page(2, 3, 11)?
  overlay["3"] = overflow_page(3, 4, 23)?
  overlay["4"] = overflow_page(4, 0, 37)?
  let snap = make_snapshot(overlay, 4)
  let local = pattern(10, 5)
  let payload_size = 10 + 508 * 2 + 7
  let full = payload.assemble_payload(snap, 1, payload_size, local, 2, 10000)?
  assert full.len() == payload_size, "assembled payload has the declared length"
  let expected = bytes.concat([local, pattern(508, 11), pattern(508, 23), pattern(7, 37)])
  assert full == expected, "overflow pages are appended in chain order"
}

test payload_rejects_broken_chains { |_|
  var cycle_overlay: Map[Bytes] = {}
  cycle_overlay["2"] = overflow_page(2, 3, 1)?
  cycle_overlay["3"] = overflow_page(3, 2, 2)?
  let cycle_snap = make_snapshot(cycle_overlay, 3)
  let cycle = match payload.assemble_payload(cycle_snap, 1, 10 + 508 * 3, pattern(10, 1), 2, 10000) {
    Err(failure.DbError.Corrupt {page: 2, ..}) => true
    else => false
  }
  assert cycle, "an overflow cycle is Corrupt naming the revisited page"

  var self_overlay: Map[Bytes] = {}
  self_overlay["2"] = raw_overflow_page(2, 1)
  let self_snap = make_snapshot(self_overlay, 2)
  let self_cycle = match payload.assemble_payload(self_snap, 1, 10 + 508, bytes.zero(0)?, 2, 10000) {
    Err(failure.DbError.Corrupt {page: 2, ..}) => true
    else => false
  }
  assert self_cycle, "a self-referential overflow page is Corrupt"

  var early_overlay: Map[Bytes] = {}
  early_overlay["2"] = overflow_page(2, 0, 1)?
  let early_snap = make_snapshot(early_overlay, 2)
  let early = match payload.assemble_payload(early_snap, 1, 508 * 2, bytes.zero(0)?, 2, 10000) {
    Err(failure.DbError.Corrupt {page: 2, ..}) => true
    else => false
  }
  assert early, "an overflow chain ending early is Corrupt"

  var extra_overlay: Map[Bytes] = {}
  extra_overlay["2"] = overflow_page(2, 3, 1)?
  extra_overlay["3"] = overflow_page(3, 0, 2)?
  let extra_snap = make_snapshot(extra_overlay, 3)
  let extra = match payload.assemble_payload(extra_snap, 1, 508, bytes.zero(0)?, 2, 10000) {
    Err(failure.DbError.Corrupt {page: 2, ..}) => true
    else => false
  }
  assert extra, "an overflow chain with extra pages past the payload is Corrupt"

  let out_of_range = match payload.assemble_payload(extra_snap, 1, 600, bytes.zero(0)?, 9, 10000) {
    Err(failure.DbError.Corrupt {page: 9, ..}) => true
    else => false
  }
  assert out_of_range, "an overflow page outside the snapshot is Corrupt naming that page"
  let zero_page = match payload.assemble_payload(extra_snap, 1, 600, bytes.zero(0)?, 0, 10000) {
    Err(failure.DbError.Corrupt {page: 0, ..}) => true
    else => false
  }
  assert zero_page, "overflow page zero is Corrupt"
}
