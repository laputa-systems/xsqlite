##! Reference tests for writable page space against SQLite's header layout and PRAGMA integrity_check. Empty databases must equal SQLite's byte for byte, 2000 random allocations and frees per page size must materialize into files SQLite accepts without freelist errors, and databases SQLite left with a long freelist must continue cleanly.

use src.api.file as file
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.storage.codec.page as pagecodec
use src.storage.integrity
use src.storage.space
use src.storage.tree.source
use src.sql.parser

type FreeCount = {trunks: Int, leaves: Int}
type RunStats = {operations: Int, checks: Int, trunks: Int, leaves: Int}
type EngineInt = {database: file.Database, value: Int}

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

proc check_empty_auto_vacuum(dir: Path) -> Result[Int] {
  var count = 0
  for mode in [1, 2] {
    let word = if mode == 2 { "INCREMENTAL" } else { "FULL" }
    let fresh = space.new_database(4096)?
    let converted = space.set_auto_vacuum(fresh, mode, lim(10))?
    let db_header = space.read_header(converted)?
    assert db_header.largest_root_page == 1, f"auto_vacuum={word} records largest root page 1"
    assert db_header.incremental_vacuum == (if mode == 2 { 1 } else { 0 }), f"auto_vacuum={word} records the incremental flag"
    assert db_header.change_counter == 1 and db_header.schema_cookie == 1 and db_header.page_count == 1, f"auto_vacuum={word} keeps the fresh counters"
    let made = dir / f"empty_auto_{mode}.db"
    materialize(converted, made)?
    let oracle_path = dir / f"empty_auto_sqlite_{mode}.db"
    {
      let db = sqlite.open(oracle_path)?
      let _ = db.execute("PRAGMA page_size=4096")?
      let _ = db.execute("VACUUM")?
      db.close()
    }
    let baseline = oracle_path.read_bytes()?
    let with_root = patched(baseline, 55, 1)?
    let expected = patched(with_root, 67, if mode == 2 { 1 } else { 0 })?
    let actual = made.read_bytes()?
    assert actual.hex() == expected.hex(), f"PRAGMA auto_vacuum={word} page 1 matches SQLite's header layout"
    let lines = integrity_lines(made)?
    assert freelist_clean(lines), f"auto_vacuum={word} empty database passes integrity_check: {joined(lines)}"
    count += 1
  }
  Ok(count)
}

proc build_auto_table(path: Path, mode: Str, rows: Int) -> Result[Unit] {
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute(f"PRAGMA auto_vacuum={mode}")?
  let _ = db.execute("CREATE TABLE big(id INTEGER PRIMARY KEY, tag TEXT, b BLOB)")?
  let _ = db.execute("CREATE INDEX big_tag ON big(tag)")?
  for i in range(rows) {
    let _ = db.execute(f"INSERT INTO big VALUES({i}, 'tag{i}', zeroblob(900))")?
  }
  db.close()
  Ok(())
}

proc check_auto_vacuum_files(dir: Path) -> Result[Int] {
  var checks = 0
  for mode in ["FULL", "INCREMENTAL"] {
    let path = dir / f"auto_{mode}.db"
    {
      let db = sqlite.open(path)?
      let _ = db.execute(f"PRAGMA auto_vacuum={mode}")?
      let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)")?
      let _ = db.execute("INSERT INTO t VALUES(1, 'a'), (2, 'b')")?
      db.close()
    }
    let snapshot = source.open_quiescent(path)?
    let opened = space.open(snapshot)?
    let db_header = space.read_header(opened)?
    assert db_header.largest_root_page == 3, f"SQLite {mode} header largest root page is 3"
    assert db_header.incremental_vacuum == (if mode == "INCREMENTAL" { 1 } else { 0 }), f"SQLite {mode} header incremental flag"
    assert opened.page_count == 3, f"SQLite {mode} database has schema, pointer map and root"
    let ptrmaps = space.pointer_map_pages(opened)?
    assert ptrmaps.len() == 1 and ptrmaps[0] == 2, f"SQLite {mode} pointer map is page 2"
    let page_two = source.read_page(opened, 2)?
    assert page_two[..5].hex() == "0100000000", f"SQLite {mode} pointer map records root page 3"
    let overwrite = match space.put_page(opened, 2, page_two, lim(10)) {
      Err(failure.DbError.Misuse {..}) => true,
      else => false,
    }
    assert overwrite, "the pointer-map page cannot be overwritten"
    let free_map = match space.free(opened, 2, lim(10)) {
      Err(failure.DbError.Misuse {..}) => true,
      else => false,
    }
    assert free_map, "the pointer-map page cannot be freed"
    let grown = space.allocate(opened, lim(100))?
    assert grown.page == 4, "auto-vacuum growth allocates past the pointer map"
    let grown_map = source.read_page(grown.snapshot, 2)?
    assert (grown_map.byte_at(5) ?? 0) == 2, "the grown page is recorded free in the pointer map"
    let cooked = space.set_schema_cookie(opened, 2, lim(100))?
    let out = dir / f"auto_{mode}_cooked.db"
    let _ = check_snapshot(cooked, out)?
    let db = sqlite.open(out)?
    let rows = db.query("SELECT id, v FROM t ORDER BY id")?
    db.close()
    assert int_cell(rows.rows[0][0]) == 1 and int_cell(rows.rows[1][0]) == 2, f"SQLite reads {mode} rows after our header rewrite"
    checks += 6
  }
  let multi_path = dir / "auto_multi.db"
  let _ = build_auto_table(multi_path, "INCREMENTAL", 110)?
  let multi_snapshot = source.open_quiescent(multi_path)?
  let multi_open = space.open(multi_snapshot)?
  let multi_maps = space.pointer_map_pages(multi_open)?
  assert multi_maps.len() >= 2, f"database spans {multi_maps.len()} pointer-map pages"
  let touched = space.set_schema_cookie(multi_open, 2, lim(100000))?
  let multi_out = dir / "auto_multi_cooked.db"
  let _ = check_snapshot(touched, multi_out)?
  let db = sqlite.open(multi_out)?
  let rows = db.query("SELECT count(*), sum(id) FROM big")?
  db.close()
  assert int_cell(rows.rows[0][0]) == 110 and int_cell(rows.rows[0][1]) == 5995, "SQLite reads all rows after rebuilding pointer maps"
  checks += 2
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
  checks += 1
  Ok(checks)
}

proc check_incremental_vacuum(dir: Path) -> Result[RunStats] {
  let base = dir / "vacuum_base.db"
  let _ = build_auto_table(base, "INCREMENTAL", 60)?
  {
    let db = sqlite.open(base, mode: .ReadWrite, busy_timeout: 0ms)?
    let _ = db.execute("DELETE FROM big WHERE id >= 10")?
    db.close()
  }
  let base_snapshot = source.open_quiescent(base)?
  let base_header = space.read_header(base_snapshot)?
  assert base_snapshot.page_count > 105 and base_snapshot.page_count <= 208, f"base database spans a second pointer-map page with {base_snapshot.page_count} pages"
  assert base_header.freelist_pages >= 80, f"base database has {base_header.freelist_pages} free pages"
  let base_ptrs = space.pointer_map_pages(base_snapshot)?
  assert base_ptrs.len() == 2, f"base database has {base_ptrs.len()} pointer-map pages"
  let limits = lim(100000)
  let partial = space.incremental_vacuum(base_snapshot, 3, limits)?
  assert partial.steps == 3, f"three incremental steps ran {partial.steps}"
  assert partial.snapshot.page_count == base_snapshot.page_count - 3, "three steps truncate three pages"
  let partial_header = space.read_header(partial.snapshot)?
  assert partial_header.freelist_pages == base_header.freelist_pages - 3, "three steps remove three free pages"
  let partial_path = dir / "vacuum_partial.db"
  let _ = check_snapshot(partial.snapshot, partial_path)?
  let full = space.incremental_vacuum(partial.snapshot, 100000, limits)?
  assert full.snapshot.page_count < partial.snapshot.page_count, "full incremental vacuum truncates more pages"
  let full_header = space.read_header(full.snapshot)?
  assert full_header.freelist_pages == 0 and full_header.freelist_trunk == 0, "full incremental vacuum empties the freelist"
  assert full.snapshot.page_count <= 105, "full incremental vacuum removes the second pointer-map page"
  let full_maps = space.pointer_map_pages(full.snapshot)?
  assert full_maps.len() == 1 and full_maps[0] == 2, "only the first pointer-map page remains"
  let full_path = dir / "vacuum_full.db"
  let _ = check_snapshot(full.snapshot, full_path)?
  let db = sqlite.open(full_path)?
  let rows = db.query("SELECT count(*), sum(id) FROM big")?
  db.close()
  assert int_cell(rows.rows[0][0]) == 10 and int_cell(rows.rows[0][1]) == 45, "rows survive incremental vacuum"
  let expected_final = base_snapshot.page_count - base_header.freelist_pages - base_ptrs.len() + full_maps.len()
  assert full.snapshot.page_count == expected_final, f"full vacuum page count {full.snapshot.page_count} matches live pages plus pointer maps {expected_final}"
  Ok(RunStats(operations: full.steps, checks: 2, trunks: 0, leaves: 0))
}

pure engine_limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 100000, sort_rows: 1000)
}

proc engine_step(db: file.Database, sql: Str, params: List[value.Value]) -> Result[file.Database] {
  let maybe = parser.parse_next(sql, engine_limits())?
  if maybe == null { fail "empty engine statement" }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let call = file.step(db, parsed, params)
  let _ = call.result?
  Ok(call.database)
}

proc check_engine_auto_vacuum(dir: Path) -> Result[Int] {
  let path = dir / "engine_auto.db"
  var db = file.open(path, conn.OpenCreate, engine_limits())?
  db = engine_step(db, "PRAGMA auto_vacuum = INCREMENTAL", [])?
  db = engine_step(db, "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT)", [])?
  db = engine_step(db, "CREATE INDEX t_v ON t(v)", [])?
  let payload = bytes.zero(6000)?
  for i in range(10) {
    db = engine_step(db, "INSERT INTO t VALUES(?, ?)", [value.SqlInt(i), value.SqlBlob(payload)])?
  }
  db = engine_step(db, "DELETE FROM t WHERE id >= 5", [])?
  db = engine_step(db, "PRAGMA incremental_vacuum", [])?
  let _ = file.close(db)?
  let lines = integrity_lines(path)?
  assert freelist_clean(lines), f"SQLite accepts the engine's auto-vacuum database: {joined(lines)}"
  let snapshot = source.open_quiescent(path)?
  let header = space.read_header(snapshot)?
  assert header.largest_root_page > 0 and header.incremental_vacuum == 1, "engine header keeps auto-vacuum incremental flags"
  let ptrs = space.pointer_map_pages(snapshot)?
  assert ptrs.len() >= 1 and ptrs[0] == 2, "engine database uses pointer map page 2"
  {
    let check = sqlite.open(path)?
    let count = check.query("SELECT count(*) FROM t")?
    let vacuum = check.query("PRAGMA auto_vacuum")?
    check.close()
    assert int_cell(count.rows[0][0]) == 5, "rows survive SQLite read of the engine database"
    assert int_cell(vacuum.rows[0][0]) == 2, "SQLite reports the engine database as incremental auto-vacuum"
  }
  var reopened = file.open(path, conn.OpenReadWrite, engine_limits())?
  reopened = engine_step(reopened, "DROP INDEX t_v", [])?
  reopened = engine_step(reopened, "DROP TABLE t", [])?
  let _ = file.close(reopened)?
  let after_lines = integrity_lines(path)?
  assert freelist_clean(after_lines), f"SQLite accepts the engine database after DROP: {joined(after_lines)}"
  let after_snapshot = source.open_quiescent(path)?
  let after_header = space.read_header(after_snapshot)?
  assert after_header.largest_root_page == 1, f"dropping all tables lowers the largest root page to 1, got {after_header.largest_root_page}"
  let after_ptrs = space.pointer_map_pages(after_snapshot)?
  assert after_ptrs.len() == 1 and after_ptrs[0] == 2, "empty engine database keeps pointer map page 2"
  Ok(3)
}

pure vacuum_limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1048576, expression_depth: 1000, compound_terms: 1000, columns: 4096, parameters: 2048, trigger_depth: 20, dirty_pages: 100000, sort_rows: 1000)
}

proc sqlite_int(path: Path, sql: Str) -> Result[Int] {
  let db = sqlite.open(path)?
  let rows = db.query(sql)?
  db.close()
  Ok(int_cell(rows.rows[0][0]))
}

proc byte_u32(data: Bytes, at: Int) -> Int {
  ((data.byte_at(at) ?? 0) * 16777216) + ((data.byte_at(at + 1) ?? 0) * 65536) + ((data.byte_at(at + 2) ?? 0) * 256) + (data.byte_at(at + 3) ?? 0)
}

proc patched_u32(raw: Bytes, offset: Int, value: Int) -> Result[Bytes] {
  var octets: List[Int] = []
  for i in range(raw.len()) {
    if i >= offset and i < offset + 4 {
      let shift = (offset + 3 - i) * 8
      octets += [value.word_shr(shift).word_and(255)]
    } else {
      octets += [raw.byte_at(i) ?? 0]
    }
  }
  bytes.from_ints(octets)
}

proc native_integrity_ok(path: Path) -> Result[Bool] {
  let snapshot = source.open_quiescent(path)?
  let lines = integrity.integrity_check(snapshot, vacuum_limits(), null, 100)?
  if lines.len() != 1 { return Ok(false) }
  Ok(lines[0] == "ok")
}

proc check_full_auto_vacuum_commit(dir: Path) -> Result[Int] {
  var checks = 0
  let base = dir / "full_commit_base.db"
  let _ = build_auto_table(base, "INCREMENTAL", 60)?
  {
    let db = sqlite.open(base)?
    let _ = db.execute("DELETE FROM big WHERE id >= 10")?
    db.close()
  }
  let base_snapshot = source.open_quiescent(base)?
  let base_header = space.read_header(base_snapshot)?
  assert base_header.freelist_pages >= 80, f"the full-commit base database has {base_header.freelist_pages} free pages"
  let base_ptrs = space.pointer_map_pages(base_snapshot)?
  assert base_ptrs.len() == 2, f"the full-commit base database spans {base_ptrs.len()} pointer-map pages"
  let raw = base.read_bytes()?
  let crafted_bytes = patched(raw, 67, 0)?
  let crafted_path = dir / "full_commit_crafted.db"
  crafted_path.write(crafted_bytes)?
  let crafted_snapshot = source.open_quiescent(crafted_path)?
  let crafted_header = space.read_header(crafted_snapshot)?
  assert crafted_header.largest_root_page == base_header.largest_root_page, "clearing the incremental flag keeps the largest root page"
  assert crafted_header.incremental_vacuum == 0 and base_header.incremental_vacuum == 1, "the crafted database is FULL and the base is INCREMENTAL"
  let sqlite_path = dir / "full_commit_sqlite.db"
  sqlite_path.write(crafted_bytes)?
  let before_pages = sqlite_int(sqlite_path, "PRAGMA page_count")?
  let before_free = sqlite_int(sqlite_path, "PRAGMA freelist_count")?
  assert before_pages == crafted_snapshot.page_count, "SQLite reads the crafted FULL database page count"
  assert before_free == crafted_header.freelist_pages and before_free >= 80, "SQLite reads the crafted FULL freelist"
  {
    let db = sqlite.open(sqlite_path)?
    let _ = db.execute("PRAGMA user_version = 7")?
    db.close()
  }
  let sqlite_pages = sqlite_int(sqlite_path, "PRAGMA page_count")?
  let sqlite_free = sqlite_int(sqlite_path, "PRAGMA freelist_count")?
  assert sqlite_free == 0 and sqlite_pages < before_pages, f"SQLite shrinks a FULL database on commit to {sqlite_pages} pages"
  let sqlite_lines = integrity_lines(sqlite_path)?
  assert freelist_clean(sqlite_lines), f"SQLite's FULL commit shrink passes integrity_check: {joined(sqlite_lines)}"
  let sqlite_after = source.open_quiescent(sqlite_path)?
  let sqlite_after_header = space.read_header(sqlite_after)?
  let opened = space.open(crafted_snapshot)?
  let vacuumed = space.auto_vacuum_commit(opened, vacuum_limits())?
  assert vacuumed.page_count == sqlite_pages, f"FULL commit shrink page count {vacuumed.page_count} matches SQLite's {sqlite_pages}"
  let out_header = space.read_header(vacuumed)?
  assert out_header.page_count == sqlite_pages and out_header.freelist_pages == 0 and out_header.freelist_trunk == 0, "our FULL commit shrink empties the freelist and records the new page count"
  assert out_header.largest_root_page == sqlite_after_header.largest_root_page, f"largest root page {out_header.largest_root_page} matches SQLite's {sqlite_after_header.largest_root_page}"
  checks += 4
  let out = dir / "full_commit_ours.db"
  let _ = check_snapshot(vacuumed, out)?
  assert native_integrity_ok(out)?, "our integrity_check accepts the FULL commit shrink output"
  assert native_integrity_ok(sqlite_path)?, "our integrity_check accepts SQLite's FULL commit shrink output"
  let sqlite_count = sqlite_int(sqlite_path, "SELECT count(*) FROM big")?
  let our_count = sqlite_int(out, "SELECT count(*) FROM big")?
  let sqlite_sum = sqlite_int(sqlite_path, "SELECT sum(id) FROM big")?
  let our_sum = sqlite_int(out, "SELECT sum(id) FROM big")?
  assert sqlite_count == 10 and our_count == sqlite_count, f"FULL commit shrink keeps {sqlite_count} rows, ours has {our_count}"
  assert sqlite_sum == 45 and our_sum == sqlite_sum, f"FULL commit shrink keeps row sum {sqlite_sum}, ours has {our_sum}"
  checks += 3
  let incremental_unchanged = space.auto_vacuum_commit(base_snapshot, vacuum_limits())?
  assert incremental_unchanged.page_count == base_snapshot.page_count, "the FULL commit step keeps an INCREMENTAL database page count"
  assert incremental_unchanged.overlay == base_snapshot.overlay, "the FULL commit step leaves an INCREMENTAL database overlay unchanged"
  let plain = space.new_database(512)?
  let grown = space.allocate(plain, lim(100))?
  let freed = space.free(grown.snapshot, grown.page, lim(100))?
  let plain_unchanged = space.auto_vacuum_commit(freed, vacuum_limits())?
  assert plain_unchanged.page_count == freed.page_count, "the FULL commit step keeps a plain database page count"
  assert plain_unchanged.overlay == freed.overlay, "the FULL commit step leaves a plain database overlay unchanged"
  checks += 2
  let truncated_raw = crafted_bytes[..105 * 512]
  let fixed_pages = patched_u32(truncated_raw, 28, 105)?
  let change_counter = byte_u32(fixed_pages, 24)
  let truncated_bytes = patched_u32(fixed_pages, 92, change_counter)?
  let truncated_path = dir / "full_commit_truncated.db"
  truncated_path.write(truncated_bytes)?
  let truncated_snapshot = source.open_quiescent(truncated_path)?
  let refused = match space.auto_vacuum_commit(space.open(truncated_snapshot)?, vacuum_limits()) {
    Err(failure.DbError.Corrupt {page, ..}) => page == 105,
    else => false,
  }
  assert refused, "a FULL commit with the last page a pointer-map page is Corrupt naming that page"
  let trunc_db = sqlite.open(truncated_path)?
  let trunc_outcome = trunc_db.execute("PRAGMA user_version = 7")
  let _ = trunc_db.close()
  assert trunc_outcome is Err(_), "SQLite refuses a write commit when the last page is a pointer-map page"
  checks += 1
  Ok(checks)
}

proc engine_int(db: file.Database, sql: Str) -> Result[EngineInt] {
  let maybe = parser.parse_next(sql, engine_limits())?
  if maybe == null { fail "empty engine statement" }
  let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
  let call = file.step(db, parsed, [])
  let ready = call.result?
  var value = -1
  if ready.rows.len() > 0 and ready.rows[0].len() > 0 {
    match ready.rows[0][0] {
      value.SqlInt(number) => { value = number },
      else => {},
    }
  }
  Ok(EngineInt(database: call.database, value: value))
}

proc check_engine_int(db_in: file.Database, sql: Str, expected: Int, label: Str) -> Result[file.Database] {
  let call = engine_int(db_in, sql)?
  assert call.value == expected, f"{label}: engine {sql} is {call.value}, expected {expected}"
  Ok(call.database)
}

proc check_sqlite_int(sdb, sql: Str, expected: Int, label: Str) -> Result[Unit] {
  let rows = sdb.query(sql)?
  let value = int_cell(rows.rows[0][0])
  assert value == expected, f"{label}: SQLite {sql} is {value}, expected {expected}"
  Ok(())
}

proc check_sqlite_rows(sdb, expected_count: Int, expected_sum: Int, label: Str) -> Result[Unit] {
  let count_rows = sdb.query("SELECT count(*) FROM big")?
  let sum_rows = sdb.query("SELECT sum(id) FROM big")?
  let count = int_cell(count_rows.rows[0][0])
  let total = int_cell(sum_rows.rows[0][0])
  assert count == expected_count, f"{label}: SQLite row count is {count}, expected {expected_count}"
  assert total == expected_sum, f"{label}: SQLite row sum is {total}, expected {expected_sum}"
  Ok(())
}

proc check_engine_rows(db_in: file.Database, expected_count: Int, expected_sum: Int, label: Str) -> Result[file.Database] {
  let count_call = engine_int(db_in, "SELECT count(*) FROM big")?
  assert count_call.value == expected_count, f"{label}: engine row count is {count_call.value}, expected {expected_count}"
  let sum_call = engine_int(count_call.database, "SELECT sum(id) FROM big")?
  assert sum_call.value == expected_sum, f"{label}: engine row sum is {sum_call.value}, expected {expected_sum}"
  Ok(sum_call.database)
}

proc check_engine_full_auto_vacuum(dir: Path) -> Result[Int] {
  var checks = 0
  let epath = dir / "engine_full.db"
  let spath = dir / "sqlite_full.db"
  let _ = epath.remove()
  let _ = spath.remove()
  var db = file.open(epath, conn.OpenCreate, engine_limits())?
  db = engine_step(db, "PRAGMA auto_vacuum = FULL", [])?
  let sdb = sqlite.open(spath)?
  let _ = sdb.execute("PRAGMA auto_vacuum = FULL")?
  db = engine_step(db, "CREATE TABLE big(id INTEGER PRIMARY KEY, tag TEXT, b BLOB)", [])?
  let _ = sdb.execute("CREATE TABLE big(id INTEGER PRIMARY KEY, tag TEXT, b BLOB)")?
  db = engine_step(db, "CREATE INDEX big_tag ON big(tag)", [])?
  let _ = sdb.execute("CREATE INDEX big_tag ON big(tag)")?
  for i in range(12) {
    db = engine_step(db, f"INSERT INTO big VALUES({i}, 'tag{i}', zeroblob(6000))", [])?
    let _ = sdb.execute(f"INSERT INTO big VALUES({i}, 'tag{i}', zeroblob(6000))")?
  }
  let peak = space.read_header(db.connection.snapshot)?
  let sqlite_peak = int_cell(sdb.query("PRAGMA page_count")?.rows[0][0])
  assert peak.freelist_pages == 0 and peak.largest_root_page > 0 and peak.incremental_vacuum == 0, f"engine FULL inserts leave freelist {peak.freelist_pages}, largest root {peak.largest_root_page}"
  db = check_engine_int(db, "PRAGMA auto_vacuum", 1, "after inserts")?
  db = check_engine_int(db, "PRAGMA page_count", peak.page_count, "after inserts")?
  let _ = check_sqlite_int(sdb, "PRAGMA freelist_count", 0, "after inserts")?
  let _ = check_sqlite_int(sdb, "PRAGMA auto_vacuum", 1, "after inserts")?
  let _ = check_engine_rows(db, 12, 66, "after inserts")?
  let _ = check_sqlite_rows(sdb, 12, 66, "after inserts")?
  checks += 5
  db = engine_step(db, "DELETE FROM big WHERE id >= 5", [])?
  let _ = sdb.execute("DELETE FROM big WHERE id >= 5")?
  let after_delete = space.read_header(db.connection.snapshot)?
  let sqlite_after_delete = int_cell(sdb.query("PRAGMA page_count")?.rows[0][0])
  assert after_delete.freelist_pages == 0, f"FULL autocommit delete leaves freelist {after_delete.freelist_pages}"
  assert after_delete.page_count < peak.page_count, f"FULL autocommit delete shrinks {peak.page_count} pages to {after_delete.page_count}"
  assert sqlite_after_delete < sqlite_peak, "SQLite FULL autocommit delete shrinks the database"
  let _ = check_sqlite_int(sdb, "PRAGMA freelist_count", 0, "after autocommit delete")?
  let _ = check_engine_int(db, "PRAGMA page_count", after_delete.page_count, "after autocommit delete")?
  let _ = check_engine_rows(db, 5, 10, "after autocommit delete")?
  let _ = check_sqlite_rows(sdb, 5, 10, "after autocommit delete")?
  checks += 5
  let before_txn_engine = after_delete.page_count
  let before_txn_sqlite = sqlite_after_delete
  db = engine_step(db, "BEGIN", [])?
  let _ = sdb.execute("BEGIN")?
  db = engine_step(db, "DELETE FROM big WHERE id >= 2", [])?
  let _ = sdb.execute("DELETE FROM big WHERE id >= 2")?
  let mid = space.read_header(db.connection.snapshot)?
  assert mid.freelist_pages > 0, f"the engine keeps {mid.freelist_pages} free pages until COMMIT"
  assert mid.page_count == before_txn_engine, f"the engine keeps page count {mid.page_count} until COMMIT"
  let _ = check_engine_int(db, "PRAGMA page_count", before_txn_engine, "inside the transaction")?
  let sqlite_mid_free = int_cell(sdb.query("PRAGMA freelist_count")?.rows[0][0])
  let sqlite_mid_pages = int_cell(sdb.query("PRAGMA page_count")?.rows[0][0])
  assert sqlite_mid_free > 0 and sqlite_mid_pages == before_txn_sqlite, f"SQLite keeps {sqlite_mid_free} free pages and {sqlite_mid_pages} pages inside the transaction"
  checks += 3
  db = engine_step(db, "COMMIT", [])?
  let _ = sdb.execute("COMMIT")?
  let after_commit = space.read_header(db.connection.snapshot)?
  let sqlite_after_commit = int_cell(sdb.query("PRAGMA page_count")?.rows[0][0])
  assert after_commit.freelist_pages == 0, f"FULL commit leaves freelist {after_commit.freelist_pages}"
  assert after_commit.page_count < before_txn_engine, f"FULL commit shrinks {before_txn_engine} pages to {after_commit.page_count}"
  assert sqlite_after_commit < before_txn_sqlite, "SQLite FULL commit shrinks the database"
  let _ = check_sqlite_int(sdb, "PRAGMA freelist_count", 0, "after commit")?
  let _ = check_engine_int(db, "PRAGMA page_count", after_commit.page_count, "after commit")?
  let _ = check_engine_rows(db, 2, 1, "after commit")?
  let _ = check_sqlite_rows(sdb, 2, 1, "after commit")?
  checks += 5
  db = engine_step(db, "DROP INDEX big_tag", [])?
  let _ = sdb.execute("DROP INDEX big_tag")?
  let after_index = space.read_header(db.connection.snapshot)?
  assert after_index.freelist_pages == 0, f"FULL commit after dropping the index leaves freelist {after_index.freelist_pages}"
  let _ = check_sqlite_int(sdb, "PRAGMA freelist_count", 0, "after dropping the index")?
  let _ = check_engine_rows(db, 2, 1, "after dropping the index")?
  checks += 2
  db = engine_step(db, "DROP TABLE big", [])?
  let _ = sdb.execute("DROP TABLE big")?
  let after_drop = space.read_header(db.connection.snapshot)?
  let sqlite_drop_pages = int_cell(sdb.query("PRAGMA page_count")?.rows[0][0])
  assert after_drop.freelist_pages == 0, f"FULL commit after dropping every table leaves freelist {after_drop.freelist_pages}"
  assert after_drop.page_count == 1 and sqlite_drop_pages == 1, f"FULL commit after dropping every table shrinks to one page: engine {after_drop.page_count}, SQLite {sqlite_drop_pages}"
  assert after_drop.largest_root_page == 1 and after_drop.incremental_vacuum == 0, f"an empty FULL database keeps largest root page 1 and the FULL flag: {after_drop.largest_root_page}/{after_drop.incremental_vacuum}"
  let _ = check_sqlite_int(sdb, "PRAGMA page_count", 1, "after dropping every table")?
  let _ = check_sqlite_int(sdb, "PRAGMA auto_vacuum", 1, "after dropping every table")?
  let _ = check_engine_int(db, "PRAGMA page_count", 1, "after dropping every table")?
  let _ = check_engine_int(db, "PRAGMA auto_vacuum", 1, "after dropping every table")?
  checks += 6
  let _ = sdb.close()?
  let _ = file.close(db)?
  let lines = integrity_lines(epath)?
  assert freelist_clean(lines), f"SQLite accepts the engine's FULL auto-vacuum database: {joined(lines)}"
  assert native_integrity_ok(epath)?, "our integrity_check accepts the engine's FULL auto-vacuum database"
  let closed_pages = source.open_quiescent(epath)?
  let final_header = space.read_header(closed_pages)?
  assert final_header.page_count == 1 and final_header.freelist_pages == 0, "the closed engine database is one page with no freelist"
  assert sqlite_int(epath, "PRAGMA page_count")? == 1, "SQLite reads the closed engine database as one page"
  checks += 4
  Ok(checks)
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
  let auto_empty = check_empty_auto_vacuum(dir)?
  let auto_files = check_auto_vacuum_files(dir)?
  let vacuum = check_incremental_vacuum(dir)?
  let engine_auto = check_engine_auto_vacuum(dir)?
  let full_commit = check_full_auto_vacuum_commit(dir)?
  let engine_full = check_engine_full_auto_vacuum(dir)?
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
  print f"reference empty_databases={empties} auto_empty={auto_empty} auto_files={auto_files} vacuum_steps={vacuum.operations} engine_auto={engine_auto} full_commit={full_commit} engine_full={engine_full} random_operations={random_operations} integrity_checks={random_checks + multi.checks + takeover.checks + long.checks + vacuum.checks} multi_trunk={multi.trunks} sqlite_takeover_trunks={takeover.trunks} boundary_checks={bounds} negative_controls={negative} disagreements=0"
  print "reference ok"
}
