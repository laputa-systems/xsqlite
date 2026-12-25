##! Reference tests for the WAL and wal-index codec: header and frame layouts, cumulative checksums in both byte orders, salts, commit frames, recovery after damage, every truncation length and 500 single-byte changes compared with SQLite 3.54.1, plus wal-index hash and header layout against SQLite's shared-memory image.

use src.contracts.failure
use src.io.wal_format
use sqlite

type Stats = {comparisons: Int, disagreements: Int}
type LiveWal = {
  base: Bytes,
  base_unchanged: Bool,
  wal: Bytes,
  shm: Bytes,
  final_db: Bytes,
  page_count: Int,
  scan: wal_format.WalScan,
  header: wal_format.WalHeader,
}

pure zero_stats() -> Stats {
  Stats(comparisons: 0, disagreements: 0)
}

proc note(stats: Stats, ok: Bool, label: Str, detail: Str) -> Stats {
  var next = Stats(comparisons: stats.comparisons + 1, disagreements: stats.disagreements)
  if !ok {
    next.disagreements += 1
    print f"mismatch {label}: {detail}"
  }
  next
}

proc check_bool(stats: Stats, label: Str, ok: Bool) -> Stats {
  note(stats, ok, label, "condition is false")
}

proc check_int(stats: Stats, label: Str, expected: Int, actual: Int) -> Stats {
  note(stats, expected == actual, label, f"expected {expected} actual {actual}")
}

pure same_bytes(left: Bytes, right: Bytes) -> Bool {
  left.hex() == right.hex()
}

proc check_bytes(stats: Stats, label: Str, expected: Bytes, actual: Bytes) -> Stats {
  if same_bytes(expected, actual) {
    return note(stats, true, label, "")
  }
  var first = -1
  let n = if expected.len() < actual.len() { expected.len() } else { actual.len() }
  for i in range(n) {
    if first < 0 and (expected.byte_at(i) ?? -1) != (actual.byte_at(i) ?? -2) {
      first = i
    }
  }
  note(stats, false, label, f"lengths {expected.len()} {actual.len()} first byte diff {first}")
}

proc remove_if_present(path: Path) {
  match path.unlink() {
    Ok(_) => {}
    Err(_) => {}
  }
}

pure text_cell(cell: Any) -> Str {
  if cell is Str { cell } else { "" }
}

pure cell_int(cell: Any) -> Int {
  if cell is Int { cell } else { -1 }
}

proc advance_seed(seed: Int) -> Int {
  let next = (seed * 1103515245 + 12345) % 2147483648
  if next < 0 { next + 2147483648 } else { next }
}

proc build_live_wal(dir: Path, tag: Str, page_size: Int, compact: Bool) -> Result[LiveWal] {
  let db_path = dir / f"{tag}.db"
  let wal_path = dir / f"{tag}.db-wal"
  let shm_path = dir / f"{tag}.db-shm"
  remove_if_present(wal_path)
  remove_if_present(shm_path)
  remove_if_present(db_path)
  let db = sqlite.open(db_path)?
  let page_size_pragma = f"PRAGMA page_size={page_size}"
  let _ = db.execute(page_size_pragma)?
  let _ = db.execute("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)")?
  let _ = db.execute("INSERT INTO t VALUES (0, 'base')")?
  if compact {
    let _ = db.execute("CREATE TABLE u(v BLOB)")?
  }
  let _ = db.query("PRAGMA journal_mode=WAL")?
  let _ = db.query("PRAGMA wal_autocheckpoint=0")?
  let base_bytes = db_path.read_bytes()?
  let _ = db.execute("INSERT INTO t VALUES (1, 'one')")?
  if compact {
    let _ = db.execute("BEGIN IMMEDIATE")?
    let _ = db.execute("INSERT INTO t VALUES (2, 'two')")?
    let _ = db.execute("INSERT INTO u VALUES (X'010203')")?
    let _ = db.execute("COMMIT")?
    let _ = db.execute("UPDATE t SET b = 'updated' WHERE a = 0")?
  } else {
    let _ = db.execute("BEGIN IMMEDIATE")?
    let _ = db.execute("INSERT INTO t VALUES (2, 'two'), (3, 'three')")?
    let _ = db.execute("CREATE TABLE u(x BLOB)")?
    let _ = db.execute("INSERT INTO u VALUES (zeroblob(1400))")?
    let _ = db.execute("UPDATE t SET b = 'base2' WHERE a = 0")?
    let _ = db.execute("COMMIT")?
    let _ = db.execute("DELETE FROM t WHERE a = 2")?
  }
  let base_after = db_path.read_bytes()?
  let wal_bytes = wal_path.read_bytes()?
  let shm_bytes = shm_path.read_bytes()?
  let page_count_answer = db.query("PRAGMA page_count")?
  let page_count = cell_int(page_count_answer.rows[0][0])
  let _ = db.close()?
  let final_db = db_path.read_bytes()?
  remove_if_present(wal_path)
  remove_if_present(shm_path)
  let scan = wal_format.recover(wal_bytes)?
  let header_value = scan.header
  if header_value == null {
    return Err(failure.DbError.Corrupt(page: 0, message: "WAL header was not recovered"))
  }
  let header = header_value ?? wal_format.WalHeader(magic: 0, version: 0, page_size: 0, checkpoint_sequence: 0, salt: bytes.from_text(""), checksum: wal_format.Checksum(s1: 0, s2: 0), big_endian_checksums: false)
  Ok(LiveWal(
    base: base_bytes,
    base_unchanged: base_after.hex() == base_bytes.hex(),
    wal: wal_bytes,
    shm: shm_bytes,
    final_db: final_db,
    page_count: page_count,
    scan: scan,
    header: header,
  ))
}

proc recover_via_sqlite(dir: Path, base: Bytes, wal: Bytes) -> Result[Bytes] {
  let copy_db = dir / "recover.db"
  let copy_wal = dir / "recover.db-wal"
  let copy_shm = dir / "recover.db-shm"
  let copy_journal = dir / "recover.db-journal"
  remove_if_present(copy_wal)
  remove_if_present(copy_shm)
  remove_if_present(copy_journal)
  copy_db.write(base)?
  copy_wal.write(wal)?
  let db = sqlite.open(copy_db)?
  let _ = db.query("PRAGMA page_count")?
  let _ = db.close()?
  let recovered = copy_db.read_bytes()?
  remove_if_present(copy_wal)
  remove_if_present(copy_shm)
  remove_if_present(copy_journal)
  Ok(recovered)
}

proc zero_bytes(length: Int) -> Result[Bytes] {
  Ok(bytes.zero(length)?)
}

proc reconstruct(base: Bytes, scan: wal_format.WalScan, page_size: Int) -> Result[Bytes] {
  if scan.last_commit_frame == 0 {
    return Ok(base)
  }
  let final_len = scan.database_size * page_size
  var image = base
  if image.len() < final_len {
    image = bytes.concat([image, zero_bytes(final_len - image.len())?])
  }
  for frame in scan.frames {
    if frame.index <= scan.last_commit_frame {
      let target = (frame.page_number - 1) * page_size
      if target < 0 {
        return Err(failure.DbError.Corrupt(page: 0, message: "WAL frame page number is zero"))
      }
      let needed = target + page_size
      if image.len() < needed {
        image = bytes.concat([image, zero_bytes(needed - image.len())?])
      }
      var parts: List[Bytes] = []
      if target > 0 {
        parts += [image[..target]]
      }
      parts += [frame.page]
      parts += [image[needed..]]
      image = bytes.concat(parts)
    }
  }
  if image.len() < final_len {
    image = bytes.concat([image, zero_bytes(final_len - image.len())?])
  }
  Ok(image[..final_len])
}

proc check_header_decode(stats: Stats, tag: Str, wal: Bytes, header: wal_format.WalHeader) -> Result[Stats] {
  var s = stats
  let decoded = wal_format.decode_header(wal)?
  s = check_int(s, tag + " decoded magic", header.magic, decoded.magic)
  s = check_int(s, tag + " decoded version", header.version, decoded.version)
  s = check_int(s, tag + " decoded page size", header.page_size, decoded.page_size)
  s = check_int(s, tag + " decoded checkpoint sequence", header.checkpoint_sequence, decoded.checkpoint_sequence)
  s = check_bytes(s, tag + " decoded salt", header.salt, decoded.salt)
  s = check_int(s, tag + " decoded checksum s1", header.checksum.s1, decoded.checksum.s1)
  s = check_int(s, tag + " decoded checksum s2", header.checksum.s2, decoded.checksum.s2)
  s = check_bool(s, tag + " decoded byte order", header.big_endian_checksums == decoded.big_endian_checksums)
  Ok(s)
}

proc check_hash_page_slots(stats: Stats, tag: Str, shm: Bytes, max_frame: Int) -> Result[Stats] {
  var s = stats
  let max_page = wal_format.wal_index_frame_page(max_frame)?
  for p in range(max_page + 1) {
    let first_index = if p == 0 { 1 } else { wal_format.WAL_INDEX_FRAMES_FIRST_PAGE + (p - 1) * wal_format.WAL_INDEX_FRAMES_PER_PAGE + 1 }
    let last_index = if p == 0 { wal_format.WAL_INDEX_FRAMES_FIRST_PAGE } else { wal_format.WAL_INDEX_FRAMES_FIRST_PAGE + p * wal_format.WAL_INDEX_FRAMES_PER_PAGE }
    let high = if max_frame < last_index { max_frame } else { last_index }
    let expected_used = high - first_index + 1
    var used = 0
    var slots_valid = true
    for slot in range(wal_format.WAL_INDEX_HASH_SLOTS) {
      let slot_offset = wal_format.wal_index_hash_slot_offset(p, slot)?
      let value = bytes.unpack_le(shm, 2, slot_offset as UInt) ?? 0
      if value != 0 {
        used += 1
        let frame_index = first_index + value - 1
        if frame_index < first_index or frame_index > last_index or frame_index > max_frame {
          slots_valid = false
        }
      }
    }
    s = check_bool(s, tag + f" hash slots page {p} in range", slots_valid)
    s = check_int(s, tag + f" hash slot count page {p}", expected_used, used)
  }
  Ok(s)
}

proc check_index_layout(
  stats: Stats,
  tag: Str,
  shm: Bytes,
  scan: wal_format.WalScan,
  header: wal_format.WalHeader,
  page_size: Int,
) -> Result[Stats] {
  var s = stats
  if scan.last_commit_frame == 0 {
    return Ok(s)
  }
  let max_frame = scan.last_commit_frame
  let max_page = wal_format.wal_index_frame_page(max_frame)?
  s = check_bool(s, tag + " index header area present", shm.len() >= wal_format.WAL_INDEX_HEADER_AREA_SIZE)
  s = check_bool(s, tag + " index covers all used wal-index pages", shm.len() >= (max_page + 1) * wal_format.WAL_INDEX_PAGE_SIZE)
  if shm.len() < wal_format.WAL_INDEX_HEADER_AREA_SIZE {
    return Ok(s)
  }
  let first = shm[..wal_format.WAL_INDEX_HEADER_SIZE]
  let second = shm.slice(wal_format.WAL_INDEX_HEADER_SIZE, wal_format.WAL_INDEX_HEADER_SIZE)
  s = check_bytes(s, tag + " index header copies equal", first, second)
  let idx = wal_format.decode_index_header(first)?
  s = check_int(s, tag + " index version", wal_format.WAL_INDEX_VERSION, idx.version)
  s = check_bool(s, tag + " index initialized", idx.initialized)
  s = check_bool(s, tag + " index checksum byte order", idx.big_endian_checksums == header.big_endian_checksums)
  s = check_int(s, tag + " index page size", page_size, idx.page_size)
  s = check_int(s, tag + " index max frame", max_frame, idx.max_frame)
  s = check_int(s, tag + " index database size", scan.database_size, idx.database_size)
  s = check_int(s, tag + " index frame checksum s1", scan.last_commit_checksum.s1, idx.frame_checksum.s1)
  s = check_int(s, tag + " index frame checksum s2", scan.last_commit_checksum.s2, idx.frame_checksum.s2)
  s = check_bytes(s, tag + " index salt", header.salt, idx.salt)
  let encoded_index = wal_format.encode_index_header(idx)?
  s = check_bytes(s, tag + " index header re-encoded", first, encoded_index)
  let ckpt_raw = shm.slice(2 * wal_format.WAL_INDEX_HEADER_SIZE, wal_format.WAL_INDEX_CHECKPOINT_INFO_SIZE)
  let ckpt = wal_format.decode_checkpoint_info(ckpt_raw)?
  s = check_int(s, tag + " read mark count", wal_format.WAL_READ_MARK_COUNT, ckpt.read_marks.len())
  let encoded_ckpt = wal_format.encode_checkpoint_info(ckpt)?
  s = check_bytes(s, tag + " checkpoint info re-encoded", ckpt_raw, encoded_ckpt)
  for frame in scan.frames {
    if frame.index <= max_frame {
      let pg_offset = wal_format.wal_index_page_number_offset(frame.index)?
      let stored_page = bytes.unpack_le(shm, 4, pg_offset as UInt) ?? 0
      s = check_int(s, tag + f" aPgno frame {frame.index}", frame.page_number, stored_page)
      let page = wal_format.wal_index_frame_page(frame.index)?
      let target = wal_format.wal_index_slot_value(frame.index)?
      var slot = wal_format.wal_index_hash(frame.page_number)?
      var found = false
      var steps = 0
      while steps < wal_format.WAL_INDEX_HASH_SLOTS {
        let slot_offset = wal_format.wal_index_hash_slot_offset(page, slot)?
        let value = bytes.unpack_le(shm, 2, slot_offset as UInt) ?? 0
        if value == 0 {
          break
        }
        if value == target {
          found = true
          break
        }
        slot = wal_format.wal_index_next_hash(slot)?
        steps += 1
      }
      s = check_bool(s, tag + f" hash probe frame {frame.index}", found)
    }
  }
  s = check_hash_page_slots(s, tag, shm, max_frame)?
  Ok(s)
}

proc check_live_wal(stats: Stats, dir: Path, tag: Str, page_size: Int, compact: Bool) -> Result[Stats] {
  let live = build_live_wal(dir, tag, page_size, compact)?
  var s = stats
  let header = live.header
  let stride = page_size + wal_format.WAL_FRAME_HEADER_SIZE
  s = check_bool(s, tag + " base database unchanged before checkpoint", live.base_unchanged)
  s = check_int(s, tag + " header version", wal_format.WAL_VERSION, header.version)
  s = check_int(s, tag + " header page size", page_size, header.page_size)
  s = check_int(s, tag + " header magic byte order bit", if header.big_endian_checksums { 1 } else { 0 }, header.magic.word_and(1))
  s = check_bool(s, tag + " header magic table", header.magic.word_and(4294967294) == 931071618)
  s = check_int(s, tag + " salt length", 8, header.salt.len())
  s = check_header_decode(s, tag, live.wal, header)?
  let encoded_header = wal_format.encode_header(header.page_size, header.checkpoint_sequence, header.salt, header.big_endian_checksums)?
  s = check_bytes(s, tag + " encoded header", live.wal[..wal_format.WAL_HEADER_SIZE], encoded_header)
  s = check_int(s, tag + " complete frames", live.scan.frames.len(), live.scan.complete_frames)
  s = check_int(s, tag + " last commit frame", live.scan.frames.len(), live.scan.last_commit_frame)
  s = check_int(s, tag + " committed database size", live.page_count, live.scan.database_size)
  var previous = header.checksum
  var rebuilt = encoded_header
  var commits = 0
  var non_commits = 0
  for frame in live.scan.frames {
    let offset = wal_format.frame_offset(frame.index, page_size)?
    s = check_int(s, tag + f" frame {frame.index} offset", wal_format.WAL_HEADER_SIZE + (frame.index - 1) * stride, offset)
    let decoded = wal_format.decode_frame(live.wal, header, frame.index, previous)?
    s = check_int(s, tag + f" frame {frame.index} page number", frame.page_number, decoded.page_number)
    s = check_int(s, tag + f" frame {frame.index} database size", frame.database_size, decoded.database_size)
    s = check_int(s, tag + f" frame {frame.index} checksum s1", frame.checksum.s1, decoded.checksum.s1)
    s = check_int(s, tag + f" frame {frame.index} checksum s2", frame.checksum.s2, decoded.checksum.s2)
    s = check_bytes(s, tag + f" frame {frame.index} salt", header.salt, decoded.salt)
    s = check_bytes(s, tag + f" frame {frame.index} page", frame.page, decoded.page)
    s = check_bool(s, tag + f" frame {frame.index} commit flag", decoded.commit == (frame.database_size != 0))
    let frame_header = wal_format.decode_frame_header(live.wal.slice(offset, wal_format.WAL_FRAME_HEADER_SIZE))?
    s = check_int(s, tag + f" frame {frame.index} header page number", frame.page_number, frame_header.page_number)
    s = check_int(s, tag + f" frame {frame.index} header database size", frame.database_size, frame_header.database_size)
    s = check_bytes(s, tag + f" frame {frame.index} header salt", header.salt, frame_header.salt)
    s = check_int(s, tag + f" frame {frame.index} header cksum s1", frame.checksum.s1, frame_header.checksum.s1)
    s = check_int(s, tag + f" frame {frame.index} header cksum s2", frame.checksum.s2, frame_header.checksum.s2)
    let encoded = wal_format.encode_frame(header, frame.page_number, frame.database_size, frame.page, previous)?
    let raw_frame = live.wal.slice(offset, stride)
    s = check_bytes(s, tag + f" frame {frame.index} re-encoded", raw_frame, encoded.bytes)
    s = check_int(s, tag + f" frame {frame.index} encoded checksum s1", frame.checksum.s1, encoded.checksum.s1)
    s = check_int(s, tag + f" frame {frame.index} encoded checksum s2", frame.checksum.s2, encoded.checksum.s2)
    if frame.commit {
      commits += 1
    } else {
      non_commits += 1
    }
    previous = frame.checksum
    rebuilt = bytes.concat([rebuilt, encoded.bytes])
  }
  s = check_bytes(s, tag + " WAL re-encoded whole", live.wal, rebuilt)
  s = check_bool(s, tag + " recovered non-commit frames", non_commits > 0)
  s = check_bool(s, tag + " recovered multiple commits", commits >= 2)
  if live.scan.frames.len() > 0 {
    let last = live.scan.frames[live.scan.frames.len() - 1]
    s = check_int(s, tag + " last commit checksum s1", last.checksum.s1, live.scan.last_commit_checksum.s1)
    s = check_int(s, tag + " last commit checksum s2", last.checksum.s2, live.scan.last_commit_checksum.s2)
  }
  let expected = reconstruct(live.base, live.scan, page_size)?
  s = check_bytes(s, tag + " reconstruction matches SQLite close", live.final_db, expected)
  let recovered = recover_via_sqlite(dir, live.base, live.wal)?
  s = check_bytes(s, tag + " reconstruction matches SQLite recovery", recovered, expected)
  s = check_index_layout(s, tag, live.shm, live.scan, header, page_size)?
  Ok(s)
}

proc mutation_positions(total: Int, page_size: Int, frame_count: Int) -> Result[List[Int]] {
  var positions: List[Int] = []
  var used: Map[Bool] = {}
  for i in range(wal_format.WAL_HEADER_SIZE) {
    if i < total {
      positions += [i]
      used[f"{i}"] = true
    }
  }
  let stride = page_size + wal_format.WAL_FRAME_HEADER_SIZE
  for f in range(frame_count) {
    let base_offset = wal_format.WAL_HEADER_SIZE + f * stride
    for j in range(wal_format.WAL_FRAME_HEADER_SIZE) {
      let pos = base_offset + j
      if pos < total {
        match used.get(f"{pos}") {
          Ok(_) => {}
          Err(_) => {
            used[f"{pos}"] = true
            positions += [pos]
          }
        }
      }
    }
    for sample in [0, page_size / 2, page_size - 1] {
      let pos = base_offset + wal_format.WAL_FRAME_HEADER_SIZE + sample
      if pos < total {
        match used.get(f"{pos}") {
          Ok(_) => {}
          Err(_) => {
            used[f"{pos}"] = true
            positions += [pos]
          }
        }
      }
    }
  }
  var seed = 20261225
  while positions.len() < 500 {
    seed = advance_seed(seed)
    let pos = seed % total
    match used.get(f"{pos}") {
      Ok(_) => {}
      Err(_) => {
        used[f"{pos}"] = true
        positions += [pos]
      }
    }
  }
  Ok(positions)
}

proc record_outcome(outcomes: Map[Int], key: Int) -> Map[Int] {
  match outcomes.get(f"{key}") {
    Ok(count) => {
      var next = outcomes
      next[f"{key}"] = count + 1
      next
    }
    Err(_) => {
      var next = outcomes
      next[f"{key}"] = 1
      next
    }
  }
}

proc check_big_endian_wal(stats: Stats, dir: Path, live: LiveWal, page_size: Int) -> Result[Stats] {
  var s = stats
  let header = live.header
  let big_header_bytes = wal_format.encode_header(header.page_size, header.checkpoint_sequence, header.salt, true)?
  let big_header = wal_format.decode_header(big_header_bytes)?
  s = check_bool(s, "big-endian header flag", big_header.big_endian_checksums)
  s = check_int(s, "big-endian header magic", 931071619, big_header.magic)
  var previous = big_header.checksum
  var rebuilt = big_header_bytes
  for frame in live.scan.frames {
    let encoded = wal_format.encode_frame(big_header, frame.page_number, frame.database_size, frame.page, previous)?
    rebuilt = bytes.concat([rebuilt, encoded.bytes])
    previous = encoded.checksum
  }
  s = check_bool(s, "big-endian WAL differs from little-endian WAL", !same_bytes(rebuilt, live.wal))
  let scan = wal_format.recover(rebuilt)?
  s = check_int(s, "big-endian recovered frames", live.scan.frames.len(), scan.frames.len())
  s = check_int(s, "big-endian last commit frame", live.scan.last_commit_frame, scan.last_commit_frame)
  s = check_int(s, "big-endian database size", live.scan.database_size, scan.database_size)
  let expected = reconstruct(live.base, scan, page_size)?
  s = check_bytes(s, "big-endian reconstruction", live.final_db, expected)
  let actual = recover_via_sqlite(dir, live.base, rebuilt)?
  s = check_bytes(s, "big-endian SQLite recovery", expected, actual)
  Ok(s)
}

proc check_truncations(stats: Stats, dir: Path, live: LiveWal, page_size: Int) -> Result[Stats] {
  var s = stats
  let wal = live.wal
  var outcomes: Map[Int] = {}
  var cuts = 0
  for cut in range(wal.len() + 1) {
    let prefix = wal[..cut]
    let scan = wal_format.recover(prefix)?
    let expected = reconstruct(live.base, scan, page_size)?
    let actual = recover_via_sqlite(dir, live.base, prefix)?
    s = check_bytes(s, f"truncation {cut}", expected, actual)
    outcomes = record_outcome(outcomes, scan.last_commit_frame)
    cuts += 1
  }
  s = check_int(s, "truncation count", wal.len() + 1, cuts)
  s = check_bool(s, "truncations exercise several last commits", outcomes.len() >= 4)
  Ok(s)
}

proc check_mutations(stats: Stats, dir: Path, live: LiveWal, page_size: Int) -> Result[Stats] {
  var s = stats
  let wal = live.wal
  s = check_bool(s, "mutation WAL has at least 500 bytes", wal.len() >= 500)
  let positions = mutation_positions(wal.len(), page_size, live.scan.frames.len())?
  s = check_int(s, "mutation count", 500, positions.len())
  var outcomes: Map[Int] = {}
  for i in range(positions.len()) {
    let pos = positions[i]
    let old = wal.byte_at(pos) ?? 0
    var replacement = (old * 131 + i * 17 + 7) % 256
    if replacement == old {
      replacement = (old + 1) % 256
    }
    let mutated = bytes.concat([wal[..pos], bytes.from_ints([replacement])?, wal[(pos + 1)..]])
    let scan = wal_format.recover(mutated)?
    let expected = reconstruct(live.base, scan, page_size)?
    let actual = recover_via_sqlite(dir, live.base, mutated)?
    s = check_bytes(s, f"mutation {i} at byte {pos}", expected, actual)
    outcomes = record_outcome(outcomes, scan.last_commit_frame)
  }
  s = check_bool(s, "mutations exercise several recovery outcomes", outcomes.len() >= 3)
  Ok(s)
}

proc check_attached_frames(stats: Stats, dir: Path, live: LiveWal, page_size: Int) -> Result[Stats] {
  var s = stats
  let header = live.header
  let last = live.scan.frames[live.scan.frames.len() - 1]
  let non_commit = wal_format.encode_frame(header, last.page_number, 0, last.page, last.checksum)?
  let with_non_commit = bytes.concat([live.wal, non_commit.bytes])
  let scan_non_commit = wal_format.recover(with_non_commit)?
  s = check_int(s, "appended non-commit complete frames", live.scan.complete_frames + 1, scan_non_commit.complete_frames)
  s = check_int(s, "appended non-commit valid frames", live.scan.frames.len() + 1, scan_non_commit.frames.len())
  s = check_int(s, "appended non-commit last commit", live.scan.last_commit_frame, scan_non_commit.last_commit_frame)
  s = check_int(s, "appended non-commit database size", live.scan.database_size, scan_non_commit.database_size)
  s = check_bool(s, "appended frame is not a commit", !scan_non_commit.frames[scan_non_commit.frames.len() - 1].commit)
  let expected_non_commit = reconstruct(live.base, scan_non_commit, page_size)?
  let actual_non_commit = recover_via_sqlite(dir, live.base, with_non_commit)?
  s = check_bytes(s, "appended non-commit SQLite recovery", expected_non_commit, actual_non_commit)
  s = check_bytes(s, "appended non-commit state matches committed state", live.final_db, actual_non_commit)
  let commit = wal_format.encode_frame(header, last.page_number, live.scan.database_size, last.page, scan_non_commit.frames[scan_non_commit.frames.len() - 1].checksum)?
  let with_commit = bytes.concat([with_non_commit, commit.bytes])
  let scan_commit = wal_format.recover(with_commit)?
  s = check_int(s, "appended commit last frame", scan_commit.frames.len(), scan_commit.last_commit_frame)
  s = check_int(s, "appended commit database size", live.scan.database_size, scan_commit.database_size)
  s = check_int(s, "appended commit checksum s1", commit.checksum.s1, scan_commit.last_commit_checksum.s1)
  s = check_int(s, "appended commit checksum s2", commit.checksum.s2, scan_commit.last_commit_checksum.s2)
  let expected_commit = reconstruct(live.base, scan_commit, page_size)?
  let actual_commit = recover_via_sqlite(dir, live.base, with_commit)?
  s = check_bytes(s, "appended commit SQLite recovery", expected_commit, actual_commit)
  s = check_bytes(s, "appended commit state matches committed state", live.final_db, actual_commit)
  Ok(s)
}

proc check_damage_cases(stats: Stats, dir: Path, live: LiveWal, page_size: Int) -> Result[Stats] {
  var s = stats
  let header = live.header
  let wal = live.wal
  let magic_replacement = if (wal.byte_at(0) ?? 0) == 55 { 56 } else { 55 }
  let magic_mutated = bytes.concat([bytes.from_ints([magic_replacement])?, wal[1..]])
  match wal_format.decode_header(magic_mutated) {
    Err(failure.DbError.NotADatabase {..}) => {
      s = check_bool(s, "bad magic decode fails closed", true)
    }
    else => {
      s = check_bool(s, "bad magic decode fails closed", false)
    }
  }
  let magic_scan = wal_format.recover(magic_mutated)?
  s = check_bool(s, "bad magic recovery ignores WAL", magic_scan.header == null and magic_scan.frames.len() == 0 and magic_scan.last_commit_frame == 0)
  let magic_expected = reconstruct(live.base, magic_scan, page_size)?
  let magic_actual = recover_via_sqlite(dir, live.base, magic_mutated)?
  s = check_bytes(s, "bad magic SQLite recovery", magic_expected, magic_actual)
  let bad_size = bytes.concat([wal[..8], bytes.from_ints([0, 0, 3, 0])?, wal[12..]])
  match wal_format.decode_header(bad_size) {
    Err(failure.DbError.Corrupt {..}) => {
      s = check_bool(s, "bad page size decode fails closed", true)
    }
    else => {
      s = check_bool(s, "bad page size decode fails closed", false)
    }
  }
  let size_scan = wal_format.recover(bad_size)?
  s = check_bool(s, "bad page size recovery ignores WAL", size_scan.header == null and size_scan.last_commit_frame == 0)
  let size_expected = reconstruct(live.base, size_scan, page_size)?
  let size_actual = recover_via_sqlite(dir, live.base, bad_size)?
  s = check_bytes(s, "bad page size SQLite recovery", size_expected, size_actual)
  let bad_salt = bytes.concat([wal[..16], bytes.from_ints([(wal.byte_at(16) ?? 0).word_xor(255)])?, wal[17..]])
  match wal_format.decode_header(bad_salt) {
    Err(failure.DbError.Corrupt {..}) => {
      s = check_bool(s, "bad header checksum decode fails closed", true)
    }
    else => {
      s = check_bool(s, "bad header checksum decode fails closed", false)
    }
  }
  let salt_scan = wal_format.recover(bad_salt)?
  s = check_bool(s, "bad header checksum recovery ignores WAL", salt_scan.header == null and salt_scan.last_commit_frame == 0)
  let bad_version_prefix = bytes.concat([wal[..4], bytes.pack_be(3007001, 4)?, wal[8..24]])
  let bad_version_sum = wal_format.checksum(bad_version_prefix, header.big_endian_checksums, wal_format.Checksum(s1: 0, s2: 0))?
  let bad_version_header = bytes.concat([bad_version_prefix, bytes.pack_be(bad_version_sum.s1, 4)?, bytes.pack_be(bad_version_sum.s2, 4)?])
  var decode_cant_open = false
  match wal_format.decode_header(bad_version_header) {
    Err(failure.DbError.CantOpen {..}) => {
      decode_cant_open = true
    }
    else => {}
  }
  s = check_bool(s, "unsupported version decode fails closed", decode_cant_open)
  let bad_version_wal = bytes.concat([bad_version_header, wal[wal_format.WAL_HEADER_SIZE..]])
  var recover_cant_open = false
  match wal_format.recover(bad_version_wal) {
    Err(failure.DbError.CantOpen {..}) => {
      recover_cant_open = true
    }
    else => {}
  }
  s = check_bool(s, "unsupported version recovery fails closed", recover_cant_open)
  let copy_db = dir / "recover.db"
  let copy_wal = dir / "recover.db-wal"
  let copy_shm = dir / "recover.db-shm"
  remove_if_present(copy_wal)
  remove_if_present(copy_shm)
  copy_db.write(live.base)?
  copy_wal.write(bad_version_wal)?
  var sqlite_rejected = false
  match sqlite.open(copy_db) {
    Ok(conn) => {
      match conn.query("PRAGMA page_count") {
        Ok(_) => {}
        Err(_) => {
          sqlite_rejected = true
        }
      }
      match conn.close() {
        Ok(_) => {}
        Err(_) => {}
      }
    }
    Err(_) => {
      sqlite_rejected = true
    }
  }
  remove_if_present(copy_wal)
  remove_if_present(copy_shm)
  s = check_bool(s, "unsupported version SQLite rejects", sqlite_rejected)
  Ok(s)
}

proc check_codec_edges(stats: Stats) -> Result[Stats] {
  var s = stats
  let salt = bytes.from_ints([1, 2, 3, 4, 5, 6, 7, 8])?
  for page_size in [512, 1024, 2048, 4096, 8192, 16384, 32768, 65536] {
    for big_endian in [false, true] {
      let encoded = wal_format.encode_header(page_size, 42, salt, big_endian)?
      s = check_int(s, f"edge header size {page_size}", wal_format.WAL_HEADER_SIZE, encoded.len())
      let decoded = wal_format.decode_header(encoded)?
      s = check_int(s, f"edge header page size {page_size}", page_size, decoded.page_size)
      s = check_int(s, f"edge header version {page_size}", wal_format.WAL_VERSION, decoded.version)
      s = check_int(s, f"edge header sequence {page_size}", 42, decoded.checkpoint_sequence)
      s = check_bytes(s, f"edge header salt {page_size}", salt, decoded.salt)
      s = check_bool(s, f"edge header byte order {page_size}", decoded.big_endian_checksums == big_endian)
      s = check_int(s, f"edge header magic {page_size}", if big_endian { 931071619 } else { 931071618 }, decoded.magic)
      let reencoded = wal_format.encode_header(decoded.page_size, decoded.checkpoint_sequence, decoded.salt, decoded.big_endian_checksums)?
      s = check_bytes(s, f"edge header roundtrip {page_size}", encoded, reencoded)
    }
  }
  match wal_format.encode_header(0, 0, salt, false) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "encode header rejects zero page size", true) }
    else => { s = check_bool(s, "encode header rejects zero page size", false) }
  }
  match wal_format.encode_header(1000, 0, salt, false) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "encode header rejects non-power page size", true) }
    else => { s = check_bool(s, "encode header rejects non-power page size", false) }
  }
  match wal_format.encode_header(512, 0, bytes.from_ints([1, 2, 3, 4, 5, 6, 7])?, false) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "encode header rejects short salt", true) }
    else => { s = check_bool(s, "encode header rejects short salt", false) }
  }
  match wal_format.decode_header(bytes.zero(31)?) {
    Err(failure.DbError.Corrupt {..}) => { s = check_bool(s, "decode header rejects truncation", true) }
    else => { s = check_bool(s, "decode header rejects truncation", false) }
  }
  let zero_checksum = wal_format.Checksum(s1: 0, s2: 0)
  let little_zero = bytes.from_ints([0, 0, 0, 0, 0, 0, 0, 0])?
  let sum_zero = wal_format.checksum(little_zero, false, zero_checksum)?
  s = check_int(s, "checksum zero s1", 0, sum_zero.s1)
  s = check_int(s, "checksum zero s2", 0, sum_zero.s2)
  let words = bytes.from_ints([1, 0, 0, 0, 2, 0, 0, 0])?
  let sum_le = wal_format.checksum(words, false, zero_checksum)?
  s = check_int(s, "checksum LE s1", 1, sum_le.s1)
  s = check_int(s, "checksum LE s2", 3, sum_le.s2)
  let sum_be = wal_format.checksum(words, true, zero_checksum)?
  s = check_int(s, "checksum BE s1", 16777216, sum_be.s1)
  s = check_int(s, "checksum BE s2", 50331648, sum_be.s2)
  let long_words = bytes.from_ints([1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0, 4, 0, 0, 0])?
  for big_endian in [false, true] {
    let whole = wal_format.checksum(long_words, big_endian, zero_checksum)?
    let first = wal_format.checksum(words, big_endian, zero_checksum)?
    let second = wal_format.checksum(long_words[8..], big_endian, first)?
    s = check_int(s, f"checksum chained s1 big={big_endian}", whole.s1, second.s1)
    s = check_int(s, f"checksum chained s2 big={big_endian}", whole.s2, second.s2)
  }
  let all_ff = bytes.from_ints([255, 255, 255, 255, 255, 255, 255, 255])?
  let sum_wrap = wal_format.checksum(all_ff, false, zero_checksum)?
  s = check_int(s, "checksum wrap s1", 4294967295, sum_wrap.s1)
  s = check_int(s, "checksum wrap s2", 4294967294, sum_wrap.s2)
  match wal_format.checksum(bytes.from_ints([1, 2, 3, 4])?, false, zero_checksum) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "checksum rejects non-multiple length", true) }
    else => { s = check_bool(s, "checksum rejects non-multiple length", false) }
  }
  match wal_format.checksum(bytes.from_text(""), false, zero_checksum) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "checksum rejects empty input", true) }
    else => { s = check_bool(s, "checksum rejects empty input", false) }
  }
  let frame_salt = bytes.from_ints([10, 20, 30, 40, 50, 60, 70, 80])?
  let frame_header = wal_format.FrameHeader(page_number: 7, database_size: 9, salt: frame_salt, checksum: wal_format.Checksum(s1: 123, s2: 456))
  let encoded_frame_header = wal_format.encode_frame_header(frame_header)?
  s = check_int(s, "frame header size", wal_format.WAL_FRAME_HEADER_SIZE, encoded_frame_header.len())
  let decoded_frame_header = wal_format.decode_frame_header(encoded_frame_header)?
  s = check_int(s, "frame header page", 7, decoded_frame_header.page_number)
  s = check_int(s, "frame header database size", 9, decoded_frame_header.database_size)
  s = check_bytes(s, "frame header salt", frame_salt, decoded_frame_header.salt)
  s = check_int(s, "frame header checksum s1", 123, decoded_frame_header.checksum.s1)
  s = check_int(s, "frame header checksum s2", 456, decoded_frame_header.checksum.s2)
  match wal_format.decode_frame_header(bytes.zero(23)?) {
    Err(failure.DbError.Corrupt {..}) => { s = check_bool(s, "decode frame header rejects truncation", true) }
    else => { s = check_bool(s, "decode frame header rejects truncation", false) }
  }
  s = check_int(s, "frame offset one", 32, wal_format.frame_offset(1, 512)?)
  s = check_int(s, "frame offset two", 32 + 512 + 24, wal_format.frame_offset(2, 512)?)
  s = check_int(s, "frame count short", 0, wal_format.frame_count(32, 512)?)
  s = check_int(s, "frame count partial", 0, wal_format.frame_count(32 + 535, 512)?)
  s = check_int(s, "frame count complete", 1, wal_format.frame_count(32 + 536, 512)?)
  match wal_format.frame_offset(0, 512) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "frame offset rejects zero index", true) }
    else => { s = check_bool(s, "frame offset rejects zero index", false) }
  }
  let header_512 = wal_format.decode_header(wal_format.encode_header(512, 0, salt, false)?)?
  match wal_format.encode_frame(header_512, 1, 0, bytes.zero(511)?, header_512.checksum) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "encode frame rejects short page", true) }
    else => { s = check_bool(s, "encode frame rejects short page", false) }
  }
  match wal_format.encode_frame(header_512, 0, 0, bytes.zero(512)?, header_512.checksum) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "encode frame rejects zero page number", true) }
    else => { s = check_bool(s, "encode frame rejects zero page number", false) }
  }
  let short_scan = wal_format.recover(bytes.from_text(""))?
  s = check_bool(s, "empty WAL has no header", short_scan.header == null and short_scan.complete_frames == 0 and short_scan.last_commit_frame == 0)
  let header_bytes = wal_format.encode_header(512, 0, salt, false)?
  let header_only = wal_format.recover(header_bytes)?
  s = check_bool(s, "exactly a header is ignored like SQLite", header_only.header == null and header_only.frames.len() == 0 and header_only.last_commit_frame == 0)
  let header_with_tail = wal_format.recover(bytes.concat([header_bytes, bytes.from_ints([0])?]))?
  s = check_bool(s, "header with partial frame has header and no frames", header_with_tail.header != null and header_with_tail.frames.len() == 0 and header_with_tail.last_commit_frame == 0)
  s = check_bool(s, "wal index hash range", (wal_format.wal_index_hash(1)? == 383) and (wal_format.wal_index_hash(3)? == 1149))
  s = check_int(s, "wal index next hash wraps", 0, wal_format.wal_index_next_hash(8191)?)
  match wal_format.wal_index_hash(0) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "wal index hash rejects zero page", true) }
    else => { s = check_bool(s, "wal index hash rejects zero page", false) }
  }
  match wal_format.wal_index_next_hash(8192) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "wal index next hash rejects out of range", true) }
    else => { s = check_bool(s, "wal index next hash rejects out of range", false) }
  }
  s = check_int(s, "wal index frame page first", 0, wal_format.wal_index_frame_page(1)?)
  s = check_int(s, "wal index frame page 4062", 0, wal_format.wal_index_frame_page(4062)?)
  s = check_int(s, "wal index frame page 4063", 1, wal_format.wal_index_frame_page(4063)?)
  s = check_int(s, "wal index frame page 8158", 1, wal_format.wal_index_frame_page(8158)?)
  s = check_int(s, "wal index frame page 8159", 2, wal_format.wal_index_frame_page(8159)?)
  s = check_int(s, "wal index slot value 1", 1, wal_format.wal_index_slot_value(1)?)
  s = check_int(s, "wal index slot value 4062", 4062, wal_format.wal_index_slot_value(4062)?)
  s = check_int(s, "wal index slot value 4063", 1, wal_format.wal_index_slot_value(4063)?)
  s = check_int(s, "wal index slot value 8158", 4096, wal_format.wal_index_slot_value(8158)?)
  s = check_int(s, "wal index slot value 8159", 1, wal_format.wal_index_slot_value(8159)?)
  s = check_int(s, "wal index page entry offset 1", 136, wal_format.wal_index_page_number_offset(1)?)
  s = check_int(s, "wal index page entry offset 4062", 16380, wal_format.wal_index_page_number_offset(4062)?)
  s = check_int(s, "wal index page entry offset 4063", 32768, wal_format.wal_index_page_number_offset(4063)?)
  s = check_int(s, "wal index hash slot offset first", 16384, wal_format.wal_index_hash_slot_offset(0, 0)?)
  s = check_int(s, "wal index hash slot offset last", 32766, wal_format.wal_index_hash_slot_offset(0, 8191)?)
  s = check_int(s, "wal index hash slot offset page one", 49152, wal_format.wal_index_hash_slot_offset(1, 0)?)
  s = check_int(s, "wal index header area constants", wal_format.WAL_INDEX_HEADER_AREA_SIZE, 2 * wal_format.WAL_INDEX_HEADER_SIZE + wal_format.WAL_INDEX_CHECKPOINT_INFO_SIZE)
  s = check_int(s, "wal index hash table fits page", wal_format.WAL_INDEX_PAGE_SIZE, wal_format.WAL_INDEX_HASH_OFFSET + wal_format.WAL_INDEX_HASH_SLOTS * 2)
  s = check_int(s, "wal index lock offset", 120, wal_format.WAL_INDEX_LOCK_OFFSET)
  let index_fixture = wal_format.WalIndexHeader(
    version: wal_format.WAL_INDEX_VERSION,
    unused: 0,
    change_counter: 5,
    initialized: true,
    big_endian_checksums: false,
    page_size: 65536,
    max_frame: 12,
    database_size: 4,
    frame_checksum: wal_format.Checksum(s1: 11, s2: 22),
    salt: salt,
    checksum: wal_format.Checksum(s1: 0, s2: 0),
  )
  let encoded_index = wal_format.encode_index_header(index_fixture)?
  s = check_int(s, "wal index header size", wal_format.WAL_INDEX_HEADER_SIZE, encoded_index.len())
  let decoded_index = wal_format.decode_index_header(encoded_index)?
  s = check_int(s, "wal index header version", wal_format.WAL_INDEX_VERSION, decoded_index.version)
  s = check_int(s, "wal index header change", 5, decoded_index.change_counter)
  s = check_int(s, "wal index header page size 64k", 65536, decoded_index.page_size)
  s = check_int(s, "wal index header max frame", 12, decoded_index.max_frame)
  s = check_int(s, "wal index header database size", 4, decoded_index.database_size)
  s = check_int(s, "wal index header frame checksum s1", 11, decoded_index.frame_checksum.s1)
  s = check_int(s, "wal index header frame checksum s2", 22, decoded_index.frame_checksum.s2)
  s = check_bytes(s, "wal index header salt", salt, decoded_index.salt)
  let bad_index_checksum = bytes.concat([encoded_index[..40], bytes.from_ints([(encoded_index.byte_at(40) ?? 0).word_xor(1)])?, encoded_index[41..]])
  match wal_format.decode_index_header(bad_index_checksum) {
    Err(failure.DbError.Corrupt {..}) => { s = check_bool(s, "wal index bad checksum rejected", true) }
    else => { s = check_bool(s, "wal index bad checksum rejected", false) }
  }
  let bad_index_version_prefix = bytes.concat([bytes.pack_le(3007001, 4)?, encoded_index[4..40]])
  let bad_index_version_sum = wal_format.checksum(bad_index_version_prefix, false, zero_checksum)?
  let bad_index_version = bytes.concat([bad_index_version_prefix, bytes.pack_le(bad_index_version_sum.s1, 4)?, bytes.pack_le(bad_index_version_sum.s2, 4)?])
  match wal_format.decode_index_header(bad_index_version) {
    Err(failure.DbError.CantOpen {..}) => { s = check_bool(s, "wal index unsupported version rejected", true) }
    else => { s = check_bool(s, "wal index unsupported version rejected", false) }
  }
  match wal_format.decode_index_header(bytes.zero(47)?) {
    Err(failure.DbError.Corrupt {..}) => { s = check_bool(s, "wal index truncation rejected", true) }
    else => { s = check_bool(s, "wal index truncation rejected", false) }
  }
  let unused_mark = wal_format.READ_MARK_NOT_USED
  let ckpt_fixture = wal_format.WalIndexCkptInfo(n_backfill: 3, read_marks: [0, 4, unused_mark, unused_mark, unused_mark], n_backfill_attempted: 7)
  let encoded_ckpt = wal_format.encode_checkpoint_info(ckpt_fixture)?
  s = check_int(s, "checkpoint info size", wal_format.WAL_INDEX_CHECKPOINT_INFO_SIZE, encoded_ckpt.len())
  let decoded_ckpt = wal_format.decode_checkpoint_info(encoded_ckpt)?
  s = check_int(s, "checkpoint nBackfill", 3, decoded_ckpt.n_backfill)
  s = check_int(s, "checkpoint nBackfillAttempted", 7, decoded_ckpt.n_backfill_attempted)
  s = check_int(s, "checkpoint read marks length", 5, decoded_ckpt.read_marks.len())
  s = check_int(s, "checkpoint read mark 1", 4, decoded_ckpt.read_marks[1])
  s = check_int(s, "checkpoint read mark 2", unused_mark, decoded_ckpt.read_marks[2])
  match wal_format.encode_checkpoint_info(wal_format.WalIndexCkptInfo(n_backfill: 0, read_marks: [0, 1, 2, 3], n_backfill_attempted: 0)) {
    Err(failure.DbError.Range {..}) => { s = check_bool(s, "checkpoint info rejects short marks", true) }
    else => { s = check_bool(s, "checkpoint info rejects short marks", false) }
  }
  match wal_format.decode_checkpoint_info(bytes.zero(39)?) {
    Err(failure.DbError.Corrupt {..}) => { s = check_bool(s, "checkpoint info rejects truncation", true) }
    else => { s = check_bool(s, "checkpoint info rejects truncation", false) }
  }
  Ok(s)
}

proc check_multipage_index(stats: Stats, dir: Path) -> Result[Stats] {
  var s = stats
  let db_path = dir / "multi.db"
  let wal_path = dir / "multi.db-wal"
  let shm_path = dir / "multi.db-shm"
  remove_if_present(wal_path)
  remove_if_present(shm_path)
  remove_if_present(db_path)
  let db = sqlite.open(db_path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute("CREATE TABLE t(a INTEGER PRIMARY KEY, b TEXT)")?
  let _ = db.query("PRAGMA journal_mode=WAL")?
  let _ = db.query("PRAGMA wal_autocheckpoint=0")?
  for i in range(4063) {
    let _ = db.execute("INSERT INTO t VALUES (?, 'x')", [i])?
  }
  let page_count_answer = db.query("PRAGMA page_count")?
  let page_count = cell_int(page_count_answer.rows[0][0])
  let wal = wal_path.read_bytes()?
  let shm = shm_path.read_bytes()?
  let _ = db.close()?
  remove_if_present(wal_path)
  remove_if_present(shm_path)
  let wal_header = wal_format.decode_header(wal)?
  let frame_total = wal_format.frame_count(wal.len(), 512)?
  s = check_bool(s, "multipage WAL spans two wal-index pages", frame_total > wal_format.WAL_INDEX_FRAMES_FIRST_PAGE)
  var pages: List[Int] = []
  for i in range(frame_total) {
    let offset = wal_format.WAL_HEADER_SIZE + i * (512 + wal_format.WAL_FRAME_HEADER_SIZE)
    let frame_header = wal_format.decode_frame_header(wal.slice(offset, wal_format.WAL_FRAME_HEADER_SIZE))?
    pages += [frame_header.page_number]
  }
  s = check_bool(s, "multipage shm covers two pages", shm.len() >= 2 * wal_format.WAL_INDEX_PAGE_SIZE)
  if shm.len() < wal_format.WAL_INDEX_HEADER_AREA_SIZE {
    return Ok(s)
  }
  let first = shm[..wal_format.WAL_INDEX_HEADER_SIZE]
  let second = shm.slice(wal_format.WAL_INDEX_HEADER_SIZE, wal_format.WAL_INDEX_HEADER_SIZE)
  s = check_bytes(s, "multipage index copies equal", first, second)
  let idx = wal_format.decode_index_header(first)?
  s = check_bool(s, "multipage index spans two pages", idx.max_frame > wal_format.WAL_INDEX_FRAMES_FIRST_PAGE)
  s = check_int(s, "multipage index max frame", frame_total, idx.max_frame)
  s = check_int(s, "multipage index page size", 512, idx.page_size)
  s = check_int(s, "multipage index database size", page_count, idx.database_size)
  s = check_bytes(s, "multipage index salt", wal_header.salt, idx.salt)
  s = check_bytes(s, "multipage index re-encoded", first, wal_format.encode_index_header(idx)?)
  let ckpt_raw = shm.slice(2 * wal_format.WAL_INDEX_HEADER_SIZE, wal_format.WAL_INDEX_CHECKPOINT_INFO_SIZE)
  let ckpt = wal_format.decode_checkpoint_info(ckpt_raw)?
  s = check_bytes(s, "multipage checkpoint info re-encoded", ckpt_raw, wal_format.encode_checkpoint_info(ckpt)?)
  let last_offset = wal_format.WAL_HEADER_SIZE + (idx.max_frame - 1) * (512 + wal_format.WAL_FRAME_HEADER_SIZE)
  let last_sum1 = bytes.unpack_be(wal, 4, (last_offset + 16) as UInt) ?? 0
  let last_sum2 = bytes.unpack_be(wal, 4, (last_offset + 20) as UInt) ?? 0
  s = check_int(s, "multipage index frame checksum s1", last_sum1, idx.frame_checksum.s1)
  s = check_int(s, "multipage index frame checksum s2", last_sum2, idx.frame_checksum.s2)
  let frame_limit = if idx.max_frame < pages.len() { idx.max_frame } else { pages.len() }
  var stored_ok = true
  var probe_ok = true
  for i in range(frame_limit) {
    let frame_index = i + 1
    let pgno = pages[i]
    let pg_offset = wal_format.wal_index_page_number_offset(frame_index)?
    let stored_pg = bytes.unpack_le(shm, 4, pg_offset as UInt) ?? 0
    if stored_pg != pgno {
      stored_ok = false
    }
    let page = wal_format.wal_index_frame_page(frame_index)?
    let target = wal_format.wal_index_slot_value(frame_index)?
    var slot = wal_format.wal_index_hash(pgno)?
    var found = false
    var steps = 0
    while steps < wal_format.WAL_INDEX_HASH_SLOTS {
      let slot_offset = wal_format.wal_index_hash_slot_offset(page, slot)?
      let value = bytes.unpack_le(shm, 2, slot_offset as UInt) ?? 0
      if value == 0 {
        break
      }
      if value == target {
        found = true
        break
      }
      slot = wal_format.wal_index_next_hash(slot)?
      steps += 1
    }
    if !found {
      probe_ok = false
    }
  }
  s = check_bool(s, "multipage aPgno entries", stored_ok)
  s = check_bool(s, "multipage hash probes", probe_ok)
  s = check_hash_page_slots(s, "multipage", shm, idx.max_frame)?
  Ok(s)
}

proc main() {
  let base = p".work/tmp"
  match base.mkdir() {
    Ok(_) => {}
    Err(_) => {}
  }
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var stats = zero_stats()
  stats = check_codec_edges(stats)?
  for page_size in [512, 4096, 65536] {
    stats = check_live_wal(stats, dir, f"live_{page_size}", page_size, false)?
  }
  stats = check_multipage_index(stats, dir)?
  let compact = build_live_wal(dir, "compact", 512, true)?
  stats = check_live_wal(stats, dir, "compact_again", 512, true)?
  stats = check_damage_cases(stats, dir, compact, 512)?
  stats = check_attached_frames(stats, dir, compact, 512)?
  stats = check_big_endian_wal(stats, dir, compact, 512)?
  stats = check_truncations(stats, dir, compact, 512)?
  stats = check_mutations(stats, dir, compact, 512)?
  let negative_expected = reconstruct(compact.base, compact.scan, 512)?
  let corrupted = bytes.concat([negative_expected[..1], bytes.from_ints([(negative_expected.byte_at(0) ?? 0).word_xor(1)])?, negative_expected[2..]])
  let negative_detected = !same_bytes(corrupted, negative_expected)
  assert negative_detected, "comparator must detect a changed database byte"
  assert stats.comparisons > 0, "reference made no comparisons"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference comparisons={stats.comparisons} disagreements={stats.disagreements} negative_control={negative_detected}"
  print "reference ok"
}
