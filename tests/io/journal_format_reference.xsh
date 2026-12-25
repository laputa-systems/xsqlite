##! Reference tests for the rollback journal format against SQLite 3.54.1: codec round trips and refusals, real journals left by killed transactions, every truncation length of a killed journal, synthetic journals replayed by SQLite, super-journal pointers, and a finished PERSIST journal.

use src.contracts.failure
use src.io.journal_format as jf
use src.storage.codec.page as page_codec
use sqlite

type Killed = {label: Str, page_size: Int, before: Bytes, after: Bytes, journal: Bytes}
type KilledSet = {hot512: Killed, hot4096: Killed, cold512: Killed, comparisons: Int}
type Pair = {before: Bytes, after: Bytes}
type OldPage = {page_number: Int, data: Bytes}
type Trial = {name: Str, nonce: Int, sector_size: Int}

pure be_bytes(value: Int, width: Int) -> Bytes {
  var out: List[Int] = []
  var shift = (width - 1) * 8
  while shift >= 0 {
    out += [value.word_shr(shift).word_and(255)]
    shift -= 8
  }
  match bytes.from_ints(out) {
    Ok(buffer) => buffer
    Err(_) => bytes.from_text("")
  }
}

pure images_agree(expected: Bytes, actual: Bytes) -> Bool {
  expected == actual
}

proc patched(data: Bytes, offset: Int, value: Int) -> Result[Bytes] {
  var octets: List[Int] = []
  for i in range(data.len()) {
    if i == offset { octets += [value] } else { octets += [data.byte_at(i) ?? 0] }
  }
  match bytes.from_ints(octets) {
    Ok(out) => Ok(out)
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
}

proc with_u32(data: Bytes, offset: Int, value: Int) -> Result[Bytes] {
  var out = data
  for i in range(4) {
    let byte = value.word_shr((3 - i) * 8).word_and(255)
    out = patched(out, offset + i, byte)?
  }
  Ok(out)
}

proc flipped(data: Bytes, offset: Int) -> Result[Bytes] {
  let current = data.byte_at(offset) ?? 0
  patched(data, offset, current.word_xor(1))
}

proc pattern_bytes(length: Int, seed: Int) -> Result[Bytes] {
  var out: List[Int] = []
  for i in range(length) {
    out += [(seed * 31 + i * 37 + (i / 7) * 11) % 256]
  }
  match bytes.from_ints(out) {
    Ok(buffer) => Ok(buffer)
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
}

proc old_pages(before: Bytes, after: Bytes, page_size: Int) -> Result[List[OldPage]> {
  let before_pages = before.len() / page_size
  let after_pages = after.len() / page_size
  var pages: List[OldPage] = []
  for index in range(before_pages) {
    let start = index * page_size
    let old_image = before[start..start + page_size]
    var differs = true
    if index < after_pages {
      let new_image = after[start..start + page_size]
      differs = old_image != new_image
    }
    if differs {
      pages += [OldPage(page_number: index + 1, data: old_image)]
    }
  }
  Ok(pages)
}

proc apply_recovery(image: Bytes, plan: jf.RecoveryPlan, page_size: Int) -> Result[Bytes] {
  var out = image
  let target_pages = plan.target_page_count
  if target_pages != null {
    let target_size = (target_pages ?? 0) * page_size
    if out.len() > target_size {
      out = out[..target_size]
    } else if out.len() < target_size and out.len() + page_size <= target_size {
      out = bytes.concat([out, bytes.zero(target_size - out.len())?])
    }
  }
  for entry in plan.pages {
    let start = (entry.page_number - 1) * page_size
    var prefix = out
    if prefix.len() < start {
      prefix = bytes.concat([prefix, bytes.zero(start - prefix.len())?])
    }
    let suffix = if prefix.len() > start + page_size { prefix[start + page_size..] } else { bytes.from_text("") }
    out = bytes.concat([prefix[..start], entry.data, suffix])
  }
  Ok(out)
}

proc sqlite_recover_once(db_path: Path, journal_path: Path, db_bytes: Bytes, journal_bytes: Bytes) -> Result[Bytes] {
  journal_path.write(journal_bytes)?
  db_path.write(db_bytes)?
  {
    let db = sqlite.open(db_path)?
    let _ = db.query("PRAGMA integrity_check")
    db.close()
  }
  db_path.read_bytes()
}

proc state_name(state: jf.JournalState) -> Str {
  match state {
    jf.Finished => "Finished"
    jf.Hot => "Hot"
    jf.Torn => "Torn"
  }
}

proc encode_journal(pages: List[OldPage], page_size: Int, target_pages: Int, nonce: Int, sector_size: Int) -> Result[Bytes] {
  let header = jf.Header(record_count: pages.len(), nonce: nonce, initial_page_count: target_pages, sector_size: sector_size, page_size: page_size)
  var parts: List[Bytes] = [jf.encode_header(header)?]
  for item in pages {
    let entry = jf.make_record(item.page_number, item.data, nonce)?
    parts += [jf.encode_record(entry)?]
  }
  Ok(bytes.concat(parts))
}

proc raw_record(page_number: Int, data: Bytes, checksum: Int) -> Result[Bytes] {
  Ok(bytes.concat([be_bytes(page_number, 4), data, be_bytes(checksum, 4)]))
}

proc raw_super_trailer(page_number: Int, name: Str, checksum: Int) -> Result[Bytes] {
  let raw = bytes.from_text(name)
  Ok(bytes.concat([be_bytes(page_number, 4), raw, be_bytes(raw.len(), 4), be_bytes(checksum, 4), jf.magic()]))
}

proc check_codec() -> Result[Int] {
  var checks = 0
  let expected_magic = bytes.from_ints([217, 213, 5, 249, 32, 161, 99, 215])?
  assert jf.magic() == expected_magic, "journal magic matches SQLite aJournalMagic"
  checks += 1

  for page_size in [512, 1024, 2048, 4096, 8192, 16384, 32768, 65536] {
    for sector_size in [32, 512, 1024, 4096, 65536] {
      let nonce = (page_size * 7 + sector_size) % 4294967296
      let header = jf.Header(record_count: 3, nonce: nonce, initial_page_count: 17, sector_size: sector_size, page_size: page_size)
      let encoded = jf.encode_header(header)?
      assert encoded.len() == sector_size, "encoded header length equals sector size"
      assert encoded[..8] == expected_magic, "encoded header starts with magic"
      assert encoded[28..] == bytes.zero(sector_size - 28)?, "sector padding is zero"
      let decoded = jf.decode_header(encoded)?
      assert decoded.record_count == header.record_count, "decoded record count"
      assert decoded.nonce == header.nonce, "decoded nonce"
      assert decoded.initial_page_count == header.initial_page_count, "decoded initial page count"
      assert decoded.sector_size == header.sector_size, "decoded sector size"
      assert decoded.page_size == header.page_size, "decoded page size"
      checks += 1
    }
  }

  for record_count in [0, 1, 2, 4294967294, 4294967295] {
    for nonce in [0, 1, 4294967295] {
      let header = jf.Header(record_count: record_count, nonce: nonce, initial_page_count: 0, sector_size: 512, page_size: 512)
      let decoded = jf.decode_header(jf.encode_header(header)?)?
      assert decoded.record_count == record_count, "record count edge roundtrip"
      assert decoded.nonce == nonce, "nonce edge roundtrip"
      assert decoded.initial_page_count == 0, "zero initial page count roundtrip"
      checks += 1
    }
  }

  let base_header = jf.Header(record_count: 2, nonce: 9, initial_page_count: 3, sector_size: 512, page_size: 512)
  let base_encoded = jf.encode_header(base_header)?
  assert jf.decode_header(bytes.from_text("")) is Err(failure.DbError.Corrupt {..}), "empty header is corrupt"
  assert jf.decode_header(base_encoded[..27]) is Err(failure.DbError.Corrupt {..}), "short header is corrupt"
  assert jf.decode_header(base_encoded[..511]) is Err(failure.DbError.Corrupt {..}), "header shorter than its sector is corrupt"
  assert jf.decode_header(patched(base_encoded, 0, 0)?) is Err(failure.DbError.Corrupt {..}), "bad magic is corrupt"
  for bad_sector in [0, 31, 33, 131072] {
    let bad = with_u32(base_encoded, 20, bad_sector)?
    assert jf.decode_header(bad) is Err(failure.DbError.Corrupt {..}), f"sector size {bad_sector} is rejected"
    let bad_header = jf.Header(record_count: 0, nonce: 0, initial_page_count: 0, sector_size: bad_sector, page_size: 512)
    assert jf.encode_header(bad_header) is Err(failure.DbError.Corrupt {..}), f"encode refuses sector size {bad_sector}"
    checks += 2
  }
  for bad_page in [0, 511, 513, 65537] {
    let bad = with_u32(base_encoded, 24, bad_page)?
    assert jf.decode_header(bad) is Err(failure.DbError.Corrupt {..}), f"page size {bad_page} is rejected"
    let bad_header = jf.Header(record_count: 0, nonce: 0, initial_page_count: 0, sector_size: 512, page_size: bad_page)
    assert jf.encode_header(bad_header) is Err(failure.DbError.Corrupt {..}), f"encode refuses page size {bad_page}"
    checks += 2
  }
  assert jf.encode_header(jf.Header(record_count: -1, nonce: 0, initial_page_count: 0, sector_size: 512, page_size: 512)) is Err(failure.DbError.Range {..}), "negative record count is refused"
  assert jf.encode_header(jf.Header(record_count: 4294967296, nonce: 0, initial_page_count: 0, sector_size: 512, page_size: 512)) is Err(failure.DbError.Range {..}), "record count above 32 bits is refused"
  assert jf.encode_header(jf.Header(record_count: 0, nonce: -1, initial_page_count: 0, sector_size: 512, page_size: 512)) is Err(failure.DbError.Range {..}), "negative nonce is refused"
  assert jf.encode_header(jf.Header(record_count: 0, nonce: 0, initial_page_count: -1, sector_size: 512, page_size: 512)) is Err(failure.DbError.Range {..}), "negative page count is refused"
  checks += 4

  assert jf.header_offset(0, 512)? == 0, "offset zero stays zero"
  assert jf.header_offset(512, 512)? == 512, "aligned offset stays"
  assert jf.header_offset(513, 512)? == 1024, "offset advances to next sector"
  assert jf.header_offset(1032, 512)? == 1536, "offset rounds past records"
  assert jf.header_offset(1552, 512)? == 2048, "offset rounds records to next sector"
  assert jf.header_offset(1, 4096)? == 4096, "first byte rounds to sector"
  assert jf.header_offset(4097, 4096)? == 8192, "offset past sector rounds again"
  assert jf.header_offset(-1, 512) is Err(failure.DbError.Range {..}), "negative offset refused"
  assert jf.header_offset(0, 0) is Err(failure.DbError.Corrupt {..}), "invalid sector refused"
  checks += 9

  for page_size in [512, 4096] {
    for seed in [0, 1, 17] {
      let nonce = 305419896 + seed * 7919
      let data = pattern_bytes(page_size, seed)?
      let checksum = jf.page_checksum(data, nonce)?
      assert checksum >= 0 and checksum <= 4294967295, "checksum is unsigned 32-bit"
      let page_number = 1 + seed * 5
      let entry = jf.make_record(page_number, data, nonce)?
      assert entry.checksum == checksum, "make_record stores the checksum"
      let encoded = jf.encode_record(entry)?
      assert encoded.len() == page_size + 8, "record length is page size plus eight"
      let decoded = jf.decode_record(encoded, 0, page_size, nonce)?
      assert decoded.next == encoded.len(), "decoded record next offset"
      assert decoded.checksum_valid, "decoded record checksum matches nonce"
      assert decoded.record.page_number == page_number, "decoded page number"
      assert decoded.record.data == data, "decoded page image"
      assert decoded.record.checksum == checksum, "decoded checksum"
      assert jf.encode_record(decoded.record)? == encoded, "record encode roundtrip matches bytes"
      let corrupted = patched(encoded, encoded.len() - 1, (encoded.byte_at(encoded.len() - 1) ?? 0).word_xor(1))?
      let bad_decoded = jf.decode_record(corrupted, 0, page_size, nonce)?
      assert !bad_decoded.checksum_valid, "wrong stored checksum is detected"
      assert jf.decode_record(encoded[..encoded.len() - 1], 0, page_size, nonce) is Err(failure.DbError.Corrupt {..}), "truncated record is corrupt"
      checks += 8
    }
  }
  let sample = pattern_bytes(512, 3)?
  assert jf.page_checksum(sample, -1) is Err(failure.DbError.Range {..}), "negative nonce refused"
  assert jf.page_checksum(pattern_bytes(100, 0)?, 0) is Err(failure.DbError.Range {..}), "non-page data length refused"
  assert jf.make_record(0, sample, 0) is Err(failure.DbError.Range {..}), "page number zero refused"
  let lock_page = page_codec.lock_byte_page(512)?
  assert jf.make_record(lock_page, sample, 0) is Err(failure.DbError.Unsupported {..}), "lock-byte page refused"
  assert jf.make_record(4294967296, sample, 0) is Err(failure.DbError.Range {..}), "page number above 32 bits refused"
  let good_record = jf.make_record(1, sample, 0)?
  assert jf.encode_record(jf.PageRecord(page_number: 1, data: sample, checksum: -1)) is Err(failure.DbError.Range {..}), "negative checksum refused"
  assert jf.encode_record(jf.PageRecord(page_number: 1, data: sample, checksum: 4294967296)) is Err(failure.DbError.Range {..}), "checksum above 32 bits refused"
  assert jf.decode_record(bytes.from_text(""), 0, 512, 0) is Err(failure.DbError.Corrupt {..}), "empty record refused"
  assert jf.decode_record(jf.encode_record(good_record)?, 1, 512, 0) is Err(failure.DbError.Corrupt {..}), "offset past record refused"
  assert jf.page_checksum(sample, 0)? != jf.page_checksum(sample, 1)?, "nonce changes the checksum"
  checks += 9

  let valid_names = ["db-mj1234569AB", "a/b/c-mjABCDEF9ef", "x.db-mj000000900"]
  for name in valid_names {
    assert jf.is_super_journal_name(name), f"valid super-journal name {name}"
  }
  let invalid_names = ["", "short", "db-mj1234569A", "db-mj1234568AB", "db-xj1234569AB", "db-mj12345G9AB", "db-mj1234569A"]
  for name in invalid_names {
    assert !jf.is_super_journal_name(name), f"invalid super-journal name {name}"
  }
  assert jf.super_journal_checksum("é-mj1234569AB")? == 609, "super-journal checksum treats bytes as signed"
  checks += 2

  for name in valid_names {
    let pointer = jf.make_super_journal(512, name)?
    assert pointer.page_number == lock_page, "super-journal page is the lock-byte page"
    assert pointer.checksum == jf.super_journal_checksum(name)?, "super-journal checksum"
    let encoded = jf.encode_super_journal(pointer)?
    assert encoded[encoded.len() - 8..] == expected_magic, "super-journal pointer ends with magic"
    let prefix = pattern_bytes(37, 5)?
    let combined = bytes.concat([prefix, encoded])
    let decoded = jf.decode_super_journal(combined)
    if decoded != null {
      assert decoded.page_number == pointer.page_number, "decoded super page number"
      assert decoded.name == pointer.name, "decoded super name"
      assert decoded.checksum == pointer.checksum, "decoded super checksum"
    } else {
      assert false, "super-journal pointer decodes"
    }
    checks += 5
    assert jf.decode_super_journal(flipped(encoded, encoded.len() - 12)?) == null, "super-journal checksum corruption rejects pointer"
    assert jf.decode_super_journal(flipped(encoded, encoded.len() - 1)?) == null, "super-journal magic corruption rejects pointer"
    assert jf.decode_super_journal(encoded[..encoded.len() - 1]) == null, "truncated super-journal pointer rejected"
    checks += 3
  }
  let bad_pointer = jf.SuperJournal(page_number: lock_page, name: "db-mj1234569AB", checksum: 0)
  assert jf.encode_super_journal(bad_pointer) is Err(failure.DbError.Corrupt {..}), "wrong super checksum refused on encode"
  let zero_page_pointer = jf.SuperJournal(page_number: 0, name: "db-mj1234569AB", checksum: jf.super_journal_checksum("db-mj1234569AB")?)
  assert jf.encode_super_journal(zero_page_pointer) is Err(failure.DbError.Range {..}), "zero super-journal page number refused"
  assert jf.make_super_journal(512, "not-a-super-name") is Err(failure.DbError.Corrupt {..}), "bad super name refused"
  let nul_name = match bytes.concat([bytes.from_text("db"), bytes.from_ints([0])?, bytes.from_text("-mj1234569AB")]).utf8() {
    Ok(text) => text
    Err(_) => ""
  }
  assert jf.make_super_journal(512, nul_name) is Err(failure.DbError.Corrupt {..}), "NUL super name refused"
  assert jf.make_super_journal(1000, "db-mj1234569AB") is Err(failure.DbError.Range {..}), "invalid page size refused for super page"
  checks += 5

  let empty_plan = jf.recovery(bytes.from_text(""), false)
  assert empty_plan.state == jf.Finished, "empty journal is Finished"
  assert empty_plan.target_page_count == null and empty_plan.pages.len() == 0, "empty journal plan is empty"
  let zero_plan = jf.recovery(patched(base_encoded, 0, 0)?, false)
  assert zero_plan.state == jf.Finished, "zero first byte is Finished"
  let torn_plan = jf.recovery(patched(base_encoded, 0, 1)?, false)
  assert torn_plan.state == jf.Torn, "bad magic with nonzero first byte is Torn"
  assert torn_plan.target_page_count == null and torn_plan.pages.len() == 0, "torn first header has no rollback action"
  checks += 4

  Ok(checks)
}

proc prepare_database(db_path: Path, page_size: Int) -> Result[Unit] {
  {
    let db = sqlite.open(db_path)?
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, body BLOB)")?
    let _ = db.execute("INSERT INTO t VALUES(1, zeroblob(200))")?
    let _ = db.execute("INSERT INTO t VALUES(2, zeroblob(200))")?
    db.close()
  }
  Ok(())
}

proc run_child(db_path: Path, ready_path: Path, cache_size: Int, inserts: Int, blob_len: Int) -> Result[Unit] {
  let db = sqlite.open(db_path)?
  let _ = db.query("PRAGMA journal_mode=DELETE")?
  let _ = db.execute(f"PRAGMA cache_size={cache_size}")?
  let _ = db.execute("BEGIN")?
  for i in range(inserts) {
    let _ = db.execute("INSERT INTO t VALUES(?, zeroblob(?))", params: [100 + i, blob_len])?
  }
  ready_path.write("ready")?
  time.sleep(60s)?
  db.close()
  Ok(())
}

proc capture_killed(dir: Path, label: Str, page_size: Int, cache_size: Int, inserts: Int, blob_len: Int) -> Result[Killed] {
  let db_path = dir / f"{label}.db"
  let journal_path = dir / f"{label}.db-journal"
  let ready_path = dir / f"{label}.ready"
  db_path.unlink() ?? { |_| () }
  journal_path.unlink() ?? { |_| () }
  ready_path.unlink() ?? { |_| () }
  prepare_database(db_path, page_size)?
  let before = db_path.read_bytes()?
  let exe = applet.current_exe()?
  let script = path.absolute(process.script_path()?)?
  env ({
    JF_CHILD: "true",
    JF_DB: db_path.display(),
    JF_READY: ready_path.display(),
    JF_CACHE: f"{cache_size}",
    JF_INSERTS: f"{inserts}",
    JF_BLOB: f"{blob_len}",
  }) {
    let child = spawn run $exe $script ?
    var reaped = false
    defer {
      if !reaped {
        let _ = process.kill(child.pid, signal: "KILL")
        let _ = wait child
      }
    }
    var seen = false
    for i in range(1000) {
      if ready_path.exists() ?? false {
        seen = true
        break
      }
      time.sleep(10ms)?
    }
    assert seen, f"child did not become ready for {label}"
    process.kill(child.pid, signal: "KILL")?
    let killed = wait child?
    reaped = true
    assert !killed.ok, f"child exited cleanly instead of being killed for {label}"
    ()
  }?
  assert journal_path.exists() ?? false, f"journal left after kill for {label}"
  let journal = journal_path.read_bytes()?
  let after = db_path.read_bytes()?
  Ok(Killed(label: label, page_size: page_size, before: before, after: after, journal: journal))
}

proc check_killed_journals(dir: Path) -> Result[KilledSet] {
  var comparisons = 0
  let hot512 = capture_killed(dir, "hot512", 512, 1, 2, 400)?
  let hot4096 = capture_killed(dir, "hot4096", 4096, 1, 8, 2000)?
  let cold512 = capture_killed(dir, "cold512", 512, 1000, 1, 400)?
  let candidates = [hot512, hot4096, cold512]
  let work_db = dir / "killed_work.db"
  let work_journal = dir / "killed_work.db-journal"
  for item in candidates {
    let first_byte = item.journal.byte_at(0) ?? 0
    let plan = jf.recovery(item.journal, false)
    let page_size = item.page_size
    let page_count = item.before.len() / page_size
    let expected = apply_recovery(item.after, plan, page_size)?
    let actual = sqlite_recover_once(work_db, work_journal, item.after, item.journal)?
    if first_byte != 0 {
      assert plan.state == jf.Hot, f"{item.label}: hot journal classifies as Hot, got {state_name(plan.state)}"
      assert (plan.target_page_count ?? -1) == page_count, f"{item.label}: target page count {plan.target_page_count ?? -1} equals original {page_count}"
      assert plan.pages.len() > 0, f"{item.label}: hot journal replays pages"
      assert expected == item.before, f"{item.label}: recovery plan restores the database left before the transaction"
      assert actual == item.before, f"{item.label}: SQLite restores the database left before the transaction"
      assert actual == expected, f"{item.label}: SQLite agreement with recovery plan"
      assert !(work_journal.exists() ?? true), f"{item.label}: SQLite removes the hot journal"
      let header = jf.decode_header(item.journal)?
      assert header.page_size == page_size, f"{item.label}: header page size"
      assert header.sector_size >= 512 and header.sector_size <= 65536, f"{item.label}: header sector size"
      assert header.initial_page_count == page_count, f"{item.label}: header initial page count"
      assert jf.encode_header(header)? == item.journal[..header.sector_size], f"{item.label}: re-encoded header equals SQLite header sector"
      var offset = header.sector_size
      let record_length = page_size + 8
      for index in range(header.record_count) {
        let decoded = jf.decode_record(item.journal, offset, page_size, header.nonce)?
        assert decoded.checksum_valid, f"{item.label}: real record {index} checksum matches computed checksum"
        assert jf.encode_record(decoded.record)? == item.journal[offset..offset + record_length], f"{item.label}: re-encoded record {index} equals SQLite bytes"
        offset = decoded.next
      }
      comparisons += 2 + header.record_count + 2
    } else {
      assert plan.state == jf.Finished, f"{item.label}: cold journal classifies as Finished, got {state_name(plan.state)}"
      assert plan.target_page_count == null, f"{item.label}: finished journal has no truncation target"
      assert plan.pages.len() == 0, f"{item.label}: finished journal replays no pages"
      assert expected == item.after, f"{item.label}: finished plan leaves the database unchanged"
      assert actual == item.after, f"{item.label}: SQLite leaves the database unchanged for a zero first byte"
      assert work_journal.exists() ?? false, f"{item.label}: SQLite leaves a non-hot journal in place"
      assert work_journal.read_bytes()? == item.journal, f"{item.label}: SQLite does not rewrite the non-hot journal"
      comparisons += 3
    }
  }
  Ok(KilledSet(hot512: hot512, hot4096: hot4096, cold512: cold512, comparisons: comparisons))
}

proc check_truncation_sweep(dir: Path, killed: Killed) -> Result[Int] {
  let journal = killed.journal
  let page_size = killed.page_size
  let work_db = dir / "sweep.db"
  let work_journal = dir / "sweep.db-journal"
  assert (journal.byte_at(0) ?? 0) != 0, "truncation journal starts hot"
  var comparisons = 0
  for length in range(journal.len() + 1) {
    let truncated = journal[..length]
    let plan = jf.recovery(truncated, false)
    let expected = apply_recovery(killed.after, plan, page_size)?
    let actual = sqlite_recover_once(work_db, work_journal, killed.after, truncated)?
    if !images_agree(expected, actual) {
      assert false, f"truncation {length} state {state_name(plan.state)} target {plan.target_page_count ?? -1} pages {plan.pages.len()}: SQLite bytes differ from recovery plan"
    }
    let finished = match plan.state {
      jf.Finished => true
      jf.Hot => false
      jf.Torn => false
    }
    let journal_left = work_journal.exists() ?? true
    if journal_left != finished {
      assert false, f"truncation {length} state {state_name(plan.state)}: journal presence {journal_left} differs from Finished classification"
    }
    comparisons += 1
  }
  assert comparisons == journal.len() + 1, "every truncation length compared"
  Ok(comparisons)
}

proc build_pair(dir: Path, label: Str) -> Result[Pair] {
  let base_path = dir / f"{label}_base.db"
  let new_path = dir / f"{label}_new.db"
  base_path.unlink() ?? { |_| () }
  new_path.unlink() ?? { |_| () }
  {
    let db = sqlite.open(base_path)?
    let _ = db.execute("PRAGMA page_size=512")?
    let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, body BLOB)")?
    for i in range(70) {
      let blob = pattern_bytes(20 + (i * 13) % 120, i + 1)?
      let _ = db.execute("INSERT INTO t VALUES(?, ?)", params: [i, blob])?
    }
    db.close()
  }
  let before = base_path.read_bytes()?
  new_path.write(before)?
  {
    let db = sqlite.open(new_path)?
    for i in range(12) {
      let blob = pattern_bytes(90 + i * 7, i + 500)?
      let _ = db.execute("UPDATE t SET body = ? WHERE id = ?", params: [blob, i])?
    }
    for j in range(25) {
      let blob = pattern_bytes(60 + (j * 11) % 140, j + 900)?
      let _ = db.execute("INSERT INTO t VALUES(?, ?)", params: [1000 + j, blob])?
    }
    db.close()
  }
  let after = new_path.read_bytes()?
  assert after != before, "modified database differs from base"
  assert after.len() >= before.len(), "modified database does not shrink"
  assert after.len() % 512 == 0 and before.len() % 512 == 0, "database files are whole pages"
  Ok(Pair(before: before, after: after))
}

proc check_trials(dir: Path, pair: Pair) -> Result[Int] {
  let page_size = 512
  let base_pages = pair.before.len() / page_size
  let old = old_pages(pair.before, pair.after, page_size)?
  assert old.len() >= 2, "at least two original pages differ"
  let work_db = dir / "trial_work.db"
  let work_journal = dir / "trial_work.db-journal"
  var comparisons = 0
  let trials = [
    Trial(name: "nonce_zero", nonce: 0, sector_size: 512),
    Trial(name: "nonce_one", nonce: 1, sector_size: 512),
    Trial(name: "nonce_max", nonce: 4294967295, sector_size: 512),
    Trial(name: "sector_1024", nonce: 305419896, sector_size: 1024),
    Trial(name: "sector_4096", nonce: 3735928559, sector_size: 4096),
  ]
  for trial in trials {
    let journal = encode_journal(old, page_size, base_pages, trial.nonce, trial.sector_size)?
    let plan = jf.recovery(journal, false)
    assert plan.state == jf.Hot, f"{trial.name}: synthetic journal is Hot"
    assert (plan.target_page_count ?? -1) == base_pages, f"{trial.name}: target page count"
    assert plan.pages.len() == old.len(), f"{trial.name}: replayed page count"
    for index in range(old.len()) {
      let entry = plan.pages[index]
      assert entry.page_number == old[index].page_number, f"{trial.name}: page number {index}"
      assert entry.data == old[index].data, f"{trial.name}: page image {index}"
    }
    let expected = apply_recovery(pair.after, plan, page_size)?
    assert expected == pair.before, f"{trial.name}: recovery reconstructs the original database"
    let actual = sqlite_recover_once(work_db, work_journal, pair.after, journal)?
    assert actual == pair.before, f"{trial.name}: SQLite recovers the synthetic journal to the original database"
    assert !(work_journal.exists() ?? true), f"{trial.name}: SQLite removes the recovered journal"
    comparisons += 2
  }

  let nonce = 424242
  let derived_header = jf.Header(record_count: 4294967295, nonce: nonce, initial_page_count: base_pages, sector_size: 512, page_size: page_size)
  var derived_parts: List[Bytes] = [jf.encode_header(derived_header)?]
  for item in old {
    let entry = jf.make_record(item.page_number, item.data, nonce)?
    derived_parts += [jf.encode_record(entry)?]
  }
  let derived_journal = bytes.concat(derived_parts)
  let derived_plan = jf.recovery(derived_journal, false)
  assert derived_plan.state == jf.Hot, "derived record count journal is Hot"
  assert (derived_plan.target_page_count ?? -1) == base_pages, "derived record count target"
  assert derived_plan.pages.len() == old.len(), "derived record count replays all records"
  let derived_actual = sqlite_recover_once(work_db, work_journal, pair.after, derived_journal)?
  assert derived_actual == pair.before, "SQLite derives record count from file size and recovers"
  comparisons += 1

  let checksum_nonce = 2882400001
  let first_record = jf.make_record(old[0].page_number, old[0].data, checksum_nonce)?
  let second_record = jf.make_record(old[1].page_number, old[1].data, checksum_nonce)?
  let corrupt_record = jf.PageRecord(page_number: second_record.page_number, data: second_record.data, checksum: second_record.checksum.word_xor(1))
  let corrupt_header = jf.Header(record_count: 3, nonce: checksum_nonce, initial_page_count: base_pages, sector_size: 512, page_size: page_size)
  let corrupt_journal = bytes.concat([
    jf.encode_header(corrupt_header)?,
    jf.encode_record(first_record)?,
    jf.encode_record(corrupt_record)?,
    jf.encode_record(first_record)?,
  ])
  let corrupt_plan = jf.recovery(corrupt_journal, false)
  assert corrupt_plan.state == jf.Torn, "checksum mismatch marks the journal Torn"
  assert corrupt_plan.pages.len() == 1, "checksum mismatch stops after the valid prefix"
  let corrupt_expected = apply_recovery(pair.after, corrupt_plan, page_size)?
  let corrupt_actual = sqlite_recover_once(work_db, work_journal, pair.after, corrupt_journal)?
  assert corrupt_actual == corrupt_expected, "SQLite stops at the same checksum mismatch"
  assert !(work_journal.exists() ?? true), "SQLite removes the torn journal after prefix replay"
  comparisons += 1

  let lock_page = page_codec.lock_byte_page(page_size)?
  for terminator in [0, lock_page] {
    let term_nonce = 1515870810
    let good_first = jf.make_record(old[0].page_number, old[0].data, term_nonce)?
    let later = jf.make_record(old[1].page_number, old[1].data, term_nonce)?
    let term_checksum = jf.page_checksum(old[1].data, term_nonce)?
    let term_record = raw_record(terminator, old[1].data, term_checksum)?
    let term_header = jf.Header(record_count: 3, nonce: term_nonce, initial_page_count: base_pages, sector_size: 512, page_size: page_size)
    let term_journal = bytes.concat([
      jf.encode_header(term_header)?,
      jf.encode_record(good_first)?,
      term_record,
      jf.encode_record(later)?,
    ])
    let term_plan = jf.recovery(term_journal, false)
    assert term_plan.state == jf.Torn, f"page number {terminator} terminates replay as Torn"
    assert term_plan.pages.len() == 1, f"page number {terminator} stops after the first record"
    let term_expected = apply_recovery(pair.after, term_plan, page_size)?
    let term_actual = sqlite_recover_once(work_db, work_journal, pair.after, term_journal)?
    assert term_actual == term_expected, f"SQLite stops at page number {terminator}"
    assert !(work_journal.exists() ?? true), f"journal removed after page number {terminator}"
    comparisons += 1
  }

  let skip_nonce = 195948557
  let good_page = jf.make_record(old[0].page_number, old[0].data, skip_nonce)?
  let skip_checksum = jf.page_checksum(old[0].data, skip_nonce)?.word_xor(1)
  let skipped = jf.PageRecord(page_number: base_pages + 1, data: old[0].data, checksum: skip_checksum)
  let skip_header = jf.Header(record_count: 2, nonce: skip_nonce, initial_page_count: base_pages, sector_size: 512, page_size: page_size)
  let skip_journal = bytes.concat([
    jf.encode_header(skip_header)?,
    jf.encode_record(skipped)?,
    jf.encode_record(good_page)?,
  ])
  let skip_plan = jf.recovery(skip_journal, false)
  assert skip_plan.state == jf.Hot, "skipped out-of-range page does not make the journal Torn"
  assert skip_plan.pages.len() == 1, "out-of-range page is skipped without validating its checksum"
  assert skip_plan.pages[0].page_number == old[0].page_number, "page after skipped record is replayed"
  let skip_expected = apply_recovery(pair.after, skip_plan, page_size)?
  let skip_actual = sqlite_recover_once(work_db, work_journal, pair.after, skip_journal)?
  assert skip_actual == skip_expected, "SQLite skips the out-of-range page and applies the next record"
  comparisons += 1

  let first_chunk_pages = [old[0]]
  let second_chunk_pages = old[1..]
  let multi_sector = 512
  let multi_nonce_first = 286335522
  let multi_nonce_second = 858997828
  let multi_header_first = jf.Header(record_count: first_chunk_pages.len(), nonce: multi_nonce_first, initial_page_count: base_pages, sector_size: multi_sector, page_size: page_size)
  var multi_parts: List[Bytes] = [jf.encode_header(multi_header_first)?]
  for item in first_chunk_pages {
    let entry = jf.make_record(item.page_number, item.data, multi_nonce_first)?
    multi_parts += [jf.encode_record(entry)?]
  }
  var multi_size = 0
  for part in multi_parts {
    multi_size += part.len()
  }
  let next_header_offset = jf.header_offset(multi_size, multi_sector)?
  let gap = next_header_offset - multi_size
  if gap > 0 {
    multi_parts += [bytes.zero(gap)?]
  }
  let multi_header_second = jf.Header(record_count: second_chunk_pages.len(), nonce: multi_nonce_second, initial_page_count: base_pages, sector_size: multi_sector, page_size: page_size)
  multi_parts += [jf.encode_header(multi_header_second)?]
  for item in second_chunk_pages {
    let entry = jf.make_record(item.page_number, item.data, multi_nonce_second)?
    multi_parts += [jf.encode_record(entry)?]
  }
  let multi_journal = bytes.concat(multi_parts)
  let multi_plan = jf.recovery(multi_journal, false)
  assert multi_plan.state == jf.Hot, "two-header journal is Hot"
  assert multi_plan.pages.len() == old.len(), "two-header journal replays both chunks"
  for index in range(old.len()) {
    assert multi_plan.pages[index].page_number == old[index].page_number, "multi-header page number"
    assert multi_plan.pages[index].data == old[index].data, "multi-header page image"
  }
  let multi_expected = apply_recovery(pair.after, multi_plan, page_size)?
  assert multi_expected == pair.before, "multi-header plan reconstructs base"
  let multi_actual = sqlite_recover_once(work_db, work_journal, pair.after, multi_journal)?
  assert multi_actual == pair.before, "SQLite replays a two-header journal with separate nonces"
  assert !(work_journal.exists() ?? true), "SQLite removes the multi-header journal"
  comparisons += 2

  let truncate_header = jf.Header(record_count: 0, nonce: 98765, initial_page_count: base_pages, sector_size: 512, page_size: page_size)
  let truncate_journal = jf.encode_header(truncate_header)?
  let truncate_plan = jf.recovery(truncate_journal, false)
  assert truncate_plan.state == jf.Hot, "valid header with zero records is Hot"
  assert (truncate_plan.target_page_count ?? -1) == base_pages, "zero-record header still truncates to the original page count"
  assert truncate_plan.pages.len() == 0, "zero-record header replays no pages"
  let truncate_expected = apply_recovery(pair.after, truncate_plan, page_size)?
  let truncated_bytes = pair.after[..base_pages * page_size]
  assert images_agree(truncate_expected, truncated_bytes), "zero-record plan truncates the database image"
  let truncate_actual = sqlite_recover_once(work_db, work_journal, pair.after, truncate_journal)?
  assert images_agree(truncate_actual, truncate_expected), "SQLite truncates the database for a zero-record hot header"
  assert !(work_journal.exists() ?? true), "SQLite removes the zero-record hot journal"
  comparisons += 2
  Ok(comparisons)
}

proc check_super(dir: Path, pair: Pair) -> Result[Int] {
  let page_size = 512
  let base_pages = pair.before.len() / page_size
  let old = old_pages(pair.before, pair.after, page_size)?
  assert old.len() >= 1, "at least one original page differs for super tests"
  let journal = encode_journal(old, page_size, base_pages, 324508639, 512)?
  let work_db = dir / "super_work.db"
  let work_journal = dir / "super_work.db-journal"
  let super_path = dir / "super_work.db-mj1234569AB"
  super_path.unlink() ?? { |_| () }
  let super_name = super_path.display()
  let pointer = jf.make_super_journal(page_size, super_name)?
  let trailer = jf.encode_super_journal(pointer)?
  let full = bytes.concat([journal, trailer])
  var comparisons = 0
  let decoded = jf.decode_super_journal(full)
  if decoded != null {
    assert decoded.page_number == pointer.page_number, "super pointer page number"
    assert decoded.name == pointer.name, "super pointer name"
    assert decoded.checksum == pointer.checksum, "super pointer checksum"
  } else {
    assert false, "decoded super pointer present"
  }
  comparisons += 1

  let absent_plan = jf.recovery(full, false)
  assert absent_plan.state == jf.Finished, "absent super-journal makes the journal Finished"
  assert absent_plan.target_page_count == null, "absent super-journal has no truncation target"
  assert absent_plan.pages.len() == 0, "absent super-journal replays no pages"
  let absent_actual = sqlite_recover_once(work_db, work_journal, pair.after, full)?
  assert absent_actual == pair.after, "SQLite skips playback when the super-journal is absent"
  assert !(work_journal.exists() ?? true), "SQLite finalizes the journal when the super-journal is absent"
  assert !(super_path.exists() ?? true), "absent super-journal stays absent"
  comparisons += 2

  super_path.write(bytes.concat([bytes.from_text(work_journal.display()), bytes.from_ints([0])?]))?
  let present_plan = jf.recovery(full, true)
  assert present_plan.state == jf.Hot, "present super-journal lets a Hot journal replay"
  assert (present_plan.target_page_count ?? -1) == base_pages, "present super target page count"
  assert present_plan.pages.len() == old.len(), "present super replays pages"
  let present_expected = apply_recovery(pair.after, present_plan, page_size)?
  assert present_expected == pair.before, "present super plan reconstructs base"
  let present_actual = sqlite_recover_once(work_db, work_journal, pair.after, full)?
  assert present_actual == pair.before, "SQLite rolls back a present super-journal journal"
  assert !(work_journal.exists() ?? true), "SQLite removes the journal after super recovery"
  assert !(super_path.exists() ?? true), "SQLite deletes the super-journal that names this journal"
  comparisons += 3

  super_path.write(bytes.concat([bytes.from_text(work_journal.display()), bytes.from_ints([0])?]))?
  let bad_checksum_trailer = flipped(full, full.len() - 12)?
  assert jf.decode_super_journal(bad_checksum_trailer) == null, "corrupt super checksum is not decoded"
  let bad_checksum_plan = jf.recovery(bad_checksum_trailer, false)
  assert bad_checksum_plan.state == jf.Hot, "corrupt super pointer is ignored and playback proceeds"
  let bad_checksum_expected = apply_recovery(pair.after, bad_checksum_plan, page_size)?
  assert bad_checksum_expected == pair.before, "corrupt super pointer recovery matches base"
  let bad_checksum_actual = sqlite_recover_once(work_db, work_journal, pair.after, bad_checksum_trailer)?
  assert bad_checksum_actual == pair.before, "SQLite ignores a corrupt super pointer and rolls back"
  assert super_path.exists() ?? false, "corrupt super pointer leaves the super file untouched"
  super_path.unlink() ?? { |_| () }
  comparisons += 3

  let bad_name = dir / "super_badname"
  let bad_name_text = bad_name.display()
  let bad_checksum = jf.super_journal_checksum(bad_name_text)?
  let bad_pattern_trailer = raw_super_trailer(pointer.page_number, bad_name_text, bad_checksum)?
  let bad_pattern_journal = bytes.concat([journal, bad_pattern_trailer])
  assert jf.decode_super_journal(bad_pattern_journal) == null, "super pointer with bad name pattern is rejected"
  let bad_pattern_plan = jf.recovery(bad_pattern_journal, false)
  assert bad_pattern_plan.state == jf.Hot, "bad super name pattern is ignored and playback proceeds"
  let bad_pattern_actual = sqlite_recover_once(work_db, work_journal, pair.after, bad_pattern_journal)?
  assert bad_pattern_actual == pair.before, "SQLite ignores a bad super name pattern and rolls back"
  comparisons += 2

  super_path.write(bytes.concat([bytes.from_text("other-journal"), bytes.from_ints([0])?]))?
  let other_plan = jf.recovery(full, true)
  assert other_plan.state == jf.Hot, "existing super file lets playback proceed"
  let other_actual = sqlite_recover_once(work_db, work_journal, pair.after, full)?
  assert other_actual == pair.before, "SQLite rolls back when another journal is named by the super file"
  assert super_path.exists() ?? false, "SQLite keeps a super file that does not name this journal"
  super_path.unlink() ?? { |_| () }
  comparisons += 2
  Ok(comparisons)
}

proc check_persist(dir: Path) -> Result[Int] {
  let db_path = dir / "persist.db"
  let journal_path = dir / "persist.db-journal"
  db_path.unlink() ?? { |_| () }
  journal_path.unlink() ?? { |_| () }
  {
    let db = sqlite.open(db_path)?
    let _ = db.execute("PRAGMA page_size=512")?
    let _ = db.execute("CREATE TABLE t(x INTEGER)")?
    let _ = db.execute("INSERT INTO t VALUES(1)")?
    let _ = db.query("PRAGMA journal_mode=PERSIST")?
    let _ = db.execute("INSERT INTO t VALUES(2)")?
    db.close()
  }
  assert journal_path.exists() ?? false, "PERSIST leaves a journal file after commit"
  let journal = journal_path.read_bytes()?
  assert journal.len() > 0, "PERSIST journal is nonempty"
  assert (journal.byte_at(0) ?? 1) == 0, "PERSIST finalization zeroes the first journal byte"
  let plan = jf.recovery(journal, false)
  assert plan.state == jf.Finished, "zeroed PERSIST journal is Finished"
  assert plan.pages.len() == 0 and plan.target_page_count == null, "PERSIST finished plan is empty"
  let before = db_path.read_bytes()?
  let work_db = dir / "persist_work.db"
  let work_journal = dir / "persist_work.db-journal"
  let actual = sqlite_recover_once(work_db, work_journal, before, journal)?
  assert actual == before, "SQLite leaves committed PERSIST database bytes unchanged"
  assert work_journal.exists() ?? false, "SQLite leaves the zeroed PERSIST journal file"
  assert work_journal.read_bytes()? == journal, "SQLite does not rewrite the zeroed PERSIST journal"
  Ok(3)
}

proc check_negative(pair: Pair) -> Result[Int] {
  let page_size = 512
  let base_pages = pair.before.len() / page_size
  let old = old_pages(pair.before, pair.after, page_size)?
  let journal = encode_journal(old, page_size, base_pages, 7, 512)?
  let plan = jf.recovery(journal, false)
  let expected = apply_recovery(pair.after, plan, page_size)?
  let wrong = flipped(expected, 0)?
  let caught = !images_agree(expected, wrong)
  if !caught {
    print "negative_control: FAILED"
    exit 1
  }
  print "negative_control: wrong_expectation_caught=1 mismatches=1"
  Ok(1)
}

proc main() {
  let child_flag = env.bool("JF_CHILD", false)?
  if child_flag {
    let db_path = fp"{env.get_or("JF_DB", "")?}"
    let ready_path = fp"{env.get_or("JF_READY", "")?}"
    let cache_size = env.int("JF_CACHE", 1)?
    let inserts = env.int("JF_INSERTS", 1)?
    let blob_len = env.int("JF_BLOB", 1)?
    run_child(db_path, ready_path, cache_size, inserts, blob_len)?
    return
  }

  let base = path.absolute(p".work/tmp")?
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = path.absolute(root.host_path()?)?

  let codec_checks = check_codec()?
  let killed = check_killed_journals(dir)?
  let truncations = check_truncation_sweep(dir, killed.hot512)?
  let pair = build_pair(dir, "trial")?
  let trials = check_trials(dir, pair)?
  let super = check_super(dir, pair)?
  let persist = check_persist(dir)?
  let negative = check_negative(pair)?

  let total = codec_checks + killed.comparisons + truncations + trials + super + persist + negative
  assert total > 0, "reference made no comparisons"
  assert truncations == killed.hot512.journal.len() + 1, "every truncation length was compared"
  print f"journal_sizes hot512={killed.hot512.journal.len()} hot4096={killed.hot4096.journal.len()} cold512={killed.cold512.journal.len()}"
  print f"comparisons={total} codec={codec_checks} killed={killed.comparisons} truncations={truncations} trials={trials} super={super} persist={persist} negative_controls={negative} disagreements=0"
  print "journal_format reference ok"
}
