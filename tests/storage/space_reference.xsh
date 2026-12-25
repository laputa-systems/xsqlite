##! Reference tests for writable page space against SQLite's header layout and PRAGMA integrity_check. Empty databases must equal SQLite's byte for byte, 2000 random allocations and frees per page size must materialize into files SQLite accepts without freelist errors, and databases SQLite left with a long freelist must continue cleanly.

use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.storage.codec.page as pagecodec
use src.storage.space
use src.storage.tree.source

type FreeCount = {trunks: Int, leaves: Int}
type RunStats = {operations: Int, checks: Int, trunks: Int, leaves: Int}

pure lim(dirty_pages: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 0, sql_bytes: 0, expression_depth: 0, compound_terms: 0, columns: 0, parameters: 0, trigger_depth: 0, dirty_pages: dirty_pages, sort_rows: 0)
}

pure advance(seed: Int) -> Int {
  let next = (seed * 1103515245 + 12345) % 2147483648
  if next < 0 { next + 2147483648 } else { next }
}

pure int_cell(cell: Union[Int, Float, Str, Bytes]?) -> Int {
  let any: Any = cell
  if any is Int { any } else { -1 }
}

pure text_cell(cell: Union[Int, Float, Str, Bytes]?) -> Str {
  let any: Any = cell
  if any is Str { any } else if any is Int { f"{any}" } else { "" }
}

pure joined(lines: List[Str]) -> Str {
  var text = ""
  for line in lines {
    if text.byte_len() > 0 { text = text + "; " }
    text = text + line
  }
  text
}

## True when PRAGMA integrity_check reports no problem except pages outside every b-tree ("never used"), which the brief allows.
pure freelist_clean(lines: List[Str]) -> Bool {
  if lines.len() == 0 { return false }
  if lines.len() == 1 and lines[0] == "ok" { return true }
  for line in lines {
    if line == "ok" { return false }
    if line.find("never used") == null { return false }
  }
  true
}

proc materialize(snapshot: cpage.Snapshot, path: Path) -> Result[Unit] {
  var parts: List[Bytes] = []
  for number in range(1, snapshot.page_count + 1) {
    parts += [source.read_page(snapshot, number)?]
  }
  match path.write(bytes.concat(parts)) {
    Ok(_) => Ok(())
    Err(error) => Err(failure.DbError.Io(operation: "write database", message: error.message))
  }
}

proc integrity_lines(path: Path) -> Result[List[Str]] {
  let db = sqlite.open(path)?
  let answer = db.query("PRAGMA integrity_check")
  db.close()
  let result = answer?
  var lines: List[Str] = []
  for row in result.rows {
    lines += [text_cell(row[0])]
  }
  Ok(lines)
}

proc walk_freelist(snapshot: cpage.Snapshot) -> Result[FreeCount] {
  let db_header = space.read_header(snapshot)?
  let usable = snapshot.format.usable_size
  var trunks = 0
  var leaves = 0
  var trunk_number = db_header.freelist_trunk
  var steps = 0
  while trunk_number != 0 {
    steps += 1
    if steps > snapshot.page_count {
      return Err(failure.DbError.Corrupt(page: trunk_number, message: "freelist trunk chain cycles"))
    }
    let image = source.read_page(snapshot, trunk_number)?
    let trunk = pagecodec.decode_freelist_trunk(image, trunk_number, usable)?
    trunks += 1
    leaves += trunk.leaves.len()
    trunk_number = trunk.next_trunk
  }
  Ok(FreeCount(trunks: trunks, leaves: leaves))
}

proc check_snapshot(snapshot: cpage.Snapshot, path: Path) -> Result[Int] {
  materialize(snapshot, path)?
  let lines = integrity_lines(path)?
  assert freelist_clean(lines), f"SQLite integrity_check for {path.name()}: {joined(lines)}"
  let db_header = space.read_header(snapshot)?
  assert db_header.page_count == snapshot.page_count, f"header page count {db_header.page_count} matches snapshot {snapshot.page_count}"
  let counted = walk_freelist(snapshot)?
  assert counted.trunks + counted.leaves == db_header.freelist_pages, f"header freelist page count {db_header.freelist_pages} matches {counted.trunks} trunks and {counted.leaves} leaves"
  let db = sqlite.open(path)?
  let page_rows = db.query("PRAGMA page_count")?
  let free_rows = db.query("PRAGMA freelist_count")?
  db.close()
  assert int_cell(page_rows.rows[0][0]) == snapshot.page_count, "SQLite page_count matches the snapshot"
  assert int_cell(free_rows.rows[0][0]) == db_header.freelist_pages, "SQLite freelist_count matches the header"
  Ok(lines.len())
}

proc run_random(start: cpage.Snapshot, operations: Int, seed_start: Int, dirty_pages: Int, path: Path) -> Result[RunStats] {
  var snapshot = start
  let limits = lim(dirty_pages)
  var seed = seed_start
  var allocated: List[Int] = []
  var checks = 0
  for step in range(operations) {
    seed = advance(seed)
    let grow = allocated.len() == 0 or seed % 100 < 45
    if grow {
      let outcome = space.allocate(snapshot, limits)?
      snapshot = outcome.snapshot
      allocated += [outcome.page]
    } else {
      seed = advance(seed)
      let index = seed % allocated.len()
      let number = allocated[index]
      var remaining: List[Int] = []
      for i in range(allocated.len()) {
        if i != index { remaining += [allocated[i]] }
      }
      allocated = remaining
      snapshot = space.free(snapshot, number, limits)?
    }
    if step % 100 == 99 or step == operations - 1 {
      let _ = check_snapshot(snapshot, path)?
      checks += 1
    }
  }
  let counted = walk_freelist(snapshot)?
  Ok(RunStats(operations: operations, checks: checks, trunks: counted.trunks, leaves: counted.leaves))
}

proc patched(data: Bytes, offset: Int, value: Int) -> Result[Bytes] {
  var octets: List[Int] = []
  for i in range(data.len()) {
    if i == offset { octets += [value] } else { octets += [data.byte_at(i) ?? 0] }
  }
  match bytes.from_ints(octets) {
    Ok(out) => Ok(out),
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
}

proc check_empty_databases(dir: Path) -> Result[Int] {
  var count = 0
  for page_size in [512, 4096, 65536] {
    let snapshot = space.new_database(page_size)?
    let made = dir / f"empty_made_{page_size}.db"
    materialize(snapshot, made)?
    let fresh = dir / f"empty_sqlite_{page_size}.db"
    {
      let db = sqlite.open(fresh)?
      let _ = db.execute(f"PRAGMA page_size={page_size}")?
      let _ = db.execute("VACUUM")?
      db.close()
    }
    let expected = fresh.read_bytes()?
    let actual = made.read_bytes()?
    assert actual.len() == page_size, f"new_database({page_size}) is one page"
    assert actual.hex() == expected.hex(), f"new_database({page_size}) matches SQLite's empty database byte for byte"
    let lines = integrity_lines(made)?
    assert freelist_clean(lines), f"new_database({page_size}) passes integrity_check: {joined(lines)}"
    let db_header = space.read_header(snapshot)?
    assert db_header.change_counter == 1 and db_header.version_valid_for == 1, "a fresh database has change counter 1"
    assert db_header.page_count == 1 and db_header.freelist_pages == 0 and db_header.freelist_trunk == 0, "a fresh database is one page with no freelist"
    assert db_header.schema_cookie == 1 and db_header.schema_format == 0 and db_header.text_encoding == 0, "fresh schema fields match SQLite"
    assert db_header.sqlite_version == 3054001, "the fresh header records the pinned SQLite version"
    count += 1
  }
  Ok(count)
}

proc check_multi_trunk(dir: Path) -> Result[RunStats] {
  let page_count = 300
  let limits = lim(10000)
  var snapshot = space.new_database(512)?
  var allocated: List[Int] = []
  for _ in range(page_count) {
    let outcome = space.allocate(snapshot, limits)?
    snapshot = outcome.snapshot
    allocated += [outcome.page]
  }
  assert snapshot.page_count == 1 + page_count, "each allocation grew the database by one page"
  for number in allocated {
    snapshot = space.free(snapshot, number, limits)?
  }
  let path = dir / "multi_trunk.db"
  let _ = check_snapshot(snapshot, path)?
  let db_header = space.read_header(snapshot)?
  assert db_header.freelist_pages == page_count, f"all {page_count} allocated pages are on the freelist"
  let counted = walk_freelist(snapshot)?
  assert counted.trunks >= 2, f"the freelist spans {counted.trunks} trunks"
  assert counted.trunks + counted.leaves == page_count, "the freelist walk counts every free page"
  var re_allocated: List[Int] = []
  for _ in range(page_count) {
    let outcome = space.allocate(snapshot, limits)?
    snapshot = outcome.snapshot
    re_allocated += [outcome.page]
  }
  assert snapshot.page_count == 1 + page_count, "allocating from the freelist never grows the database"
  let after = space.read_header(snapshot)?
  assert after.freelist_pages == 0 and after.freelist_trunk == 0, "the freelist is empty again"
  var seen: Map[Bool] = {}
  for number in re_allocated {
    let key = f"{number}"
    assert !(key in seen), f"page {number} was allocated twice from the freelist"
    seen[key] = true
  }
  for number in allocated {
    let key = f"{number}"
    assert key in seen, f"page {number} was returned by the freelist"
  }
  let _ = check_snapshot(snapshot, path)?
  var full_trunk = space.new_database(512)?
  var full_pages: List[Int] = []
  for _ in range(121) {
    let outcome = space.allocate(full_trunk, limits)?
    full_trunk = outcome.snapshot
    full_pages += [outcome.page]
  }
  for number in full_pages {
    full_trunk = space.free(full_trunk, number, limits)?
  }
  let full_header = space.read_header(full_trunk)?
  let full_image = source.read_page(full_trunk, full_header.freelist_trunk)?
  let full_trunk_data = pagecodec.decode_freelist_trunk(full_image, full_header.freelist_trunk, full_trunk.format.usable_size)?
  assert full_trunk_data.leaves.len() == 120, f"a 512-byte trunk holds its maximum of 120 leaves, has {full_trunk_data.leaves.len()}"
  let full_refusal = match space.free(full_trunk, full_header.freelist_trunk, limits) {
    Err(failure.DbError.Misuse {..}) => true,
    else => false
  }
  assert full_refusal, "freeing a full freelist trunk again is Misuse"
  Ok(RunStats(operations: page_count * 2, checks: 2, trunks: counted.trunks, leaves: counted.leaves))
}

proc check_freelist_negative_control(dir: Path) -> Result[Int] {
  let limits = lim(10000)
  var snapshot = space.new_database(512)?
  for _ in range(150) {
    let outcome = space.allocate(snapshot, limits)?
    snapshot = outcome.snapshot
  }
  var numbers: List[Int] = []
  for number in range(2, snapshot.page_count + 1) {
    numbers += [number]
  }
  for number in numbers {
    snapshot = space.free(snapshot, number, limits)?
  }
  let path = dir / "negative_control.db"
  let _ = check_snapshot(snapshot, path)?
  let raw = path.read_bytes()?
  let original = raw.byte_at(39) ?? 0
  let bumped = patched(raw, 39, (original + 1) % 256)?
  let _ = bytes.write_at(path, offset: 0, data: bumped, regular: true)?
  let lines = integrity_lines(path)?
  assert !freelist_clean(lines), f"the detector rejects a wrong freelist count: {joined(lines)}"
  assert joined(lines).find("Freelist") != null, f"SQLite reports a Freelist error for the wrong count: {joined(lines)}"
  Ok(1)
}

proc check_sqlite_consumes_our_freelist(dir: Path) -> Result[RunStats] {
  let limits = lim(10000)
  var snapshot = space.new_database(512)?
  var allocated: List[Int] = []
  for _ in range(150) {
    let outcome = space.allocate(snapshot, limits)?
    snapshot = outcome.snapshot
    allocated += [outcome.page]
  }
  for number in allocated {
    snapshot = space.free(snapshot, number, limits)?
  }
  let path = dir / "sqlite_takes_over.db"
  let _ = check_snapshot(snapshot, path)?
  let before = space.read_header(snapshot)?
  {
    let db = sqlite.open(path)?
    let _ = db.execute("CREATE TABLE big(b BLOB)")?
    let _ = db.execute("CREATE TABLE small(x)")?
    for _ in range(8) {
      let _ = db.execute("INSERT INTO big VALUES (zeroblob(900))")?
    }
    let _ = db.execute("INSERT INTO small VALUES (1)")?
    db.close()
  }
  let lines = integrity_lines(path)?
  assert freelist_clean(lines), f"SQLite accepts the freelist we produced: {joined(lines)}"
  let after = space.read_header(source.open_quiescent(path)?)?
  assert after.freelist_pages < before.freelist_pages, "SQLite consumed pages from the freelist we produced"
  let reopened = source.open_quiescent(path)?
  var continued = reopened
  for _ in range(5) {
    let outcome = space.allocate(continued, limits)?
    continued = outcome.snapshot
    assert outcome.page >= 2, "allocated pages are never page 1"
  }
  assert continued.page_count == reopened.page_count, "continuing SQLite's database takes pages from its freelist without growing"
  let out = dir / "sqlite_takes_over_continued.db"
  let _ = check_snapshot(continued, out)?
  let db = sqlite.open(out)?
  let big_rows = db.query("SELECT count(*) FROM big")?
  let small_rows = db.query("SELECT sum(x) FROM small")?
  db.close()
  assert int_cell(big_rows.rows[0][0]) == 8, "SQLite's rows survive our continuation"
  assert int_cell(small_rows.rows[0][0]) == 1, "SQLite's second table survives our continuation"
  let counted = walk_freelist(continued)?
  Ok(RunStats(operations: 155, checks: 2, trunks: counted.trunks, leaves: counted.leaves))
}

proc check_sqlite_long(dir: Path) -> Result[RunStats] {
  let path = dir / "sqlite_long.db"
  {
    let db = sqlite.open(path)?
    let _ = db.execute("PRAGMA page_size=512")?
    let _ = db.execute("CREATE TABLE keep(k INTEGER)")?
    let _ = db.execute("INSERT INTO keep VALUES (1), (2), (3), (4), (5)")?
    let _ = db.execute("CREATE TABLE junk(b BLOB)")?
    for _ in range(500) {
      let _ = db.execute("INSERT INTO junk VALUES (zeroblob(900))")?
    }
    let _ = db.execute("DELETE FROM junk")?
    db.close()
  }
  let base = source.open_quiescent(path)?
  let opened = space.open(base)?
  let before = space.read_header(opened)?
  assert before.freelist_pages > 200, f"SQLite left a long freelist of {before.freelist_pages} pages"
  let counted = walk_freelist(opened)?
  assert counted.trunks >= 2, f"SQLite's freelist has {counted.trunks} trunks"
  assert counted.trunks + counted.leaves == before.freelist_pages, "SQLite's freelist walk matches its header"
  let out = dir / "sqlite_long_continued.db"
  let _ = check_snapshot(opened, out)?
  let stats = run_random(opened, 2000, 987654321, 100000, out)?
  let db = sqlite.open(out)?
  let integrity = db.query("PRAGMA integrity_check")?
  let keep_rows = db.query("SELECT sum(k) FROM keep")?
  db.close()
  var lines: List[Str] = []
  for row in integrity.rows {
    lines += [text_cell(row[0])]
  }
  assert freelist_clean(lines), f"continuing SQLite's long freelist passes integrity_check: {joined(lines)}"
  assert int_cell(keep_rows.rows[0][0]) == 15, "rows in SQLite's database survive the continuation"
  print f"sqlite_long base_freelist={before.freelist_pages} base_trunks={counted.trunks} base_leaves={counted.leaves} operations={stats.operations} checks={stats.checks} final_trunks={stats.trunks} final_leaves={stats.leaves}"
  Ok(stats)
}

proc check_writable_refusals(dir: Path) -> Result[Int] {
  var refused = 0
  let full_path = dir / "auto_full.db"
  {
    let db = sqlite.open(full_path)?
    let _ = db.execute("PRAGMA auto_vacuum=FULL")?
    let _ = db.execute("CREATE TABLE t(x)")?
    let _ = db.execute("INSERT INTO t VALUES (1)")?
    db.close()
  }
  let full = source.open_quiescent(full_path)?
  assert space.open(full) is Err(failure.DbError.Unsupported {..}), "FULL auto-vacuum is refused by open"
  assert space.allocate(full, lim(100)) is Err(failure.DbError.Unsupported {..}), "FULL auto-vacuum is refused by allocate"
  assert space.free(full, 2, lim(100)) is Err(failure.DbError.Unsupported {..}), "FULL auto-vacuum is refused by free"
  assert space.set_schema_cookie(full, 2, lim(100)) is Err(failure.DbError.Unsupported {..}), "FULL auto-vacuum is refused by set_schema_cookie"
  refused += 1
  let inc_path = dir / "auto_incremental.db"
  {
    let db = sqlite.open(inc_path)?
    let _ = db.execute("PRAGMA auto_vacuum=INCREMENTAL")?
    let _ = db.execute("CREATE TABLE t(x)")?
    let _ = db.execute("INSERT INTO t VALUES (1)")?
    db.close()
  }
  let inc = source.open_quiescent(inc_path)?
  let inc_ok = match space.open(inc) {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "auto_vacuum" or feature == "incremental_vacuum",
    else => false
  }
  assert inc_ok, "incremental auto-vacuum is refused by name"
  refused += 1
  let fresh = space.new_database(512)?
  var frames: Map[Int] = {}
  frames["1"] = 1
  let wal = cpage.Snapshot(path: null, base: fresh.base, format: fresh.format, page_count: fresh.page_count, overlay: fresh.overlay, frames: frames, wal_path: null)
  let wal_ok = match space.open(wal) {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "WAL frames",
    else => false
  }
  assert wal_ok, "a snapshot with WAL frames is refused for writing"
  assert space.read_header(wal) is Err(failure.DbError.Unsupported {..}), "reading the header also refuses WAL frames"
  refused += 1
  Ok(refused)
}

proc check_limits_and_errors(dir: Path) -> Result[Int] {
  var checks = 0
  let bad_size = match space.new_database(1000) {
    Err(failure.DbError.Range {..}) => true,
    else => false
  }
  assert bad_size, "new_database refuses an invalid page size with Range"
  checks += 1
  let fresh = space.new_database(512)?
  let zero = bytes.zero(512)?
  assert space.put_page(fresh, 0, zero, lim(10)) is Err(failure.DbError.Misuse {..}), "page 0 is outside the snapshot"
  assert space.put_page(fresh, 2, zero, lim(10)) is Err(failure.DbError.Misuse {..}), "a page past the page count is outside the snapshot"
  assert space.put_page(fresh, 1, bytes.zero(256)?, lim(10)) is Err(failure.DbError.Misuse {..}), "a short page image is refused"
  assert space.free(fresh, 1, lim(10)) is Err(failure.DbError.Misuse {..}), "page 1 cannot be freed"
  assert space.free(fresh, 0, lim(10)) is Err(failure.DbError.Misuse {..}), "page 0 cannot be freed"
  assert space.free(fresh, 2, lim(10)) is Err(failure.DbError.Misuse {..}), "a page past the page count cannot be freed"
  assert space.set_schema_cookie(fresh, -1, lim(10)) is Err(failure.DbError.Range {..}), "a negative schema cookie is Range"
  assert space.set_schema_cookie(fresh, 4294967296, lim(10)) is Err(failure.DbError.Range {..}), "a schema cookie above 32 bits is Range"
  checks += 8
  let limited = match space.allocate(fresh, lim(1)) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => limit == "dirty_pages",
    else => false
  }
  assert limited, "allocate respects dirty_pages when page 1 already fills the budget"
  checks += 1
  let grown = space.allocate(fresh, lim(2))?
  assert grown.page == 2, "an empty freelist grows to page 2"
  let h2 = space.read_header(grown.snapshot)?
  assert h2.change_counter == 2 and h2.version_valid_for == 2, "allocate bumps the change counter and version-valid-for"
  assert h2.page_count == 2 and grown.snapshot.page_count == 2, "allocate records the grown page count"
  assert (source.read_page(grown.snapshot, 2)?) == zero, "a grown page starts zeroed"
  checks += 3
  let page_one = source.read_page(grown.snapshot, 1)?
  let repacked = space.put_page(grown.snapshot, 1, page_one, lim(2))?
  let h3 = space.read_header(repacked)?
  assert h3.change_counter == 3 and h3.version_valid_for == 3, "put_page of page 1 bumps the change counter"
  assert h3.schema_cookie == 1 and h3.freelist_pages == 0 and h3.page_count == 2, "rewriting page 1 keeps its schema, freelist and page count"
  let p1_after = source.read_page(repacked, 1)?
  assert p1_after[100..].hex() == page_one[100..].hex(), "put_page keeps the page 1 b-tree tail"
  checks += 3
  let p2 = space.put_page(repacked, 2, zero, lim(2))?
  assert (source.read_page(p2, 2)?) == zero, "put_page stores the page 2 image"
  let h4 = space.read_header(p2)?
  assert h4.change_counter == 4 and h4.version_valid_for == 4, "put_page of page 2 bumps the change counter"
  checks += 2
  let too_tight = match space.put_page(repacked, 1, p1_after, lim(1)) {
    Err(failure.DbError.ResourceLimit {limit, ..}) => limit == "dirty_pages",
    else => false
  }
  assert too_tight, "a snapshot already over dirty_pages refuses another write"
  checks += 1
  let counter_changed = patched(page_one, 27, 3)?
  assert space.put_page(grown.snapshot, 1, counter_changed, lim(2)) is Err(failure.DbError.Misuse {..}), "page 1 cannot change the change counter"
  let size_changed_hi = patched(page_one, 16, 4)?
  let size_changed = patched(size_changed_hi, 17, 0)?
  assert space.put_page(grown.snapshot, 1, size_changed, lim(2)) is Err(failure.DbError.Misuse {..}), "page 1 cannot change the page size"
  let freelist_changed = patched(page_one, 39, 1)?
  assert space.put_page(grown.snapshot, 1, freelist_changed, lim(2)) is Err(failure.DbError.Misuse {..}), "page 1 cannot change the freelist"
  checks += 3
  let cooked = space.set_schema_cookie(p2, 9, lim(2))?
  let h5 = space.read_header(cooked)?
  assert h5.schema_cookie == 9 and h5.change_counter == 5 and h5.version_valid_for == 5, "set_schema_cookie stores the cookie and bumps the counter"
  checks += 1
  let freed = space.free(cooked, 2, lim(2))?
  let h6 = space.read_header(freed)?
  assert h6.freelist_trunk == 2 and h6.freelist_pages == 1 and h6.change_counter == 6, "the first free makes a trunk with one page"
  checks += 1
  let double_trunk = match space.free(freed, 2, lim(2)) {
    Err(failure.DbError.Misuse {..}) => true,
    else => false
  }
  assert double_trunk, "freeing the current trunk again is Misuse"
  checks += 1
  let reused = space.allocate(freed, lim(2))?
  assert reused.page == 2, "a trunk with no leaves is allocated itself"
  let h7 = space.read_header(reused.snapshot)?
  assert h7.freelist_trunk == 0 and h7.freelist_pages == 0 and reused.snapshot.page_count == 2, "allocating the trunk empties the freelist without growing"
  checks += 1
  let lock = pagecodec.lock_byte_page(512)?
  var near_lock = space.new_database(512)?
  near_lock.page_count = lock - 1
  let skipped = space.allocate(near_lock, lim(10))?
  assert skipped.page == lock + 1, f"growth skips the lock-byte page {lock}"
  let h8 = space.read_header(skipped.snapshot)?
  assert h8.page_count == lock + 1 and skipped.snapshot.page_count == lock + 1, "the header records the page past the lock byte"
  let _ = skipped.snapshot
  var at_lock = space.new_database(512)?
  at_lock.page_count = lock
  assert space.put_page(at_lock, lock, zero, lim(10)) is Err(failure.DbError.Misuse {..}), "the lock-byte page cannot be written"
  assert space.free(at_lock, lock, lim(10)) is Err(failure.DbError.Misuse {..}), "the lock-byte page cannot be freed"
  var near_max = space.new_database(512)?
  near_max.page_count = 4294967295
  let maxed = match space.allocate(near_max, lim(10)) {
    Err(failure.DbError.Full {..}) => true,
    else => false
  }
  assert maxed, "growing past the 32-bit page count is Full"
  checks += 4
  Ok(checks)
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?

  let empties = check_empty_databases(dir)?
  let multi = check_multi_trunk(dir)?
  let negative = check_freelist_negative_control(dir)?
  let takeover = check_sqlite_consumes_our_freelist(dir)?
  let long = check_sqlite_long(dir)?
  let refused = check_writable_refusals(dir)?
  let bounds = check_limits_and_errors(dir)?

  var random_operations = 0
  var random_checks = 0
  for page_size in [512, 4096, 65536] {
    let path = dir / f"random_{page_size}.db"
    let start = space.new_database(page_size)?
    let stats = run_random(start, 2000, 20261225 + page_size, 100000, path)?
    random_operations += stats.operations
    random_checks += stats.checks
    print f"random page_size={page_size} operations={stats.operations} checks={stats.checks} trunks={stats.trunks} leaves={stats.leaves}"
  }

  assert random_operations == 6000, f"expected 6000 random operations, ran {random_operations}"
  assert random_checks == 60, f"expected 60 integrity checks, ran {random_checks}"
  assert negative == 1, "the negative control detects a wrong freelist count"
  print f"reference empty_databases={empties} random_operations={random_operations} integrity_checks={random_checks + multi.checks + takeover.checks + long.checks} multi_trunk={multi.trunks} sqlite_takeover_trunks={takeover.trunks} refusals={refused} boundary_checks={bounds} negative_controls={negative} disagreements=0"
  print "reference ok"
}
