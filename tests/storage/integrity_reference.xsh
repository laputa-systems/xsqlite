##! Reference tests for read-only integrity walk against SQLite's PRAGMA integrity_check, quick_check and foreign_key_check. Clean synthetic databases must agree on "ok", deterministic single-byte corruptions must agree on ok versus not ok, every page is reached at most once and a deliberately wrong expectation is caught.

use src.contracts.failure
use src.contracts.page as cpage
use src.storage.codec.header
use src.storage.codec.page as pagecodec
use src.storage.integrity
use src.storage.tree.source
use src.contracts.transaction

type Counts = {checks: Int, good: Int, bad: Int}
type MapEntry = {page_number: Int, map_page: Int, offset: Int, kind: Int, parent: Int}

pure lim(dirty_pages: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: dirty_pages, sort_rows: 1000)
}

pure advance(seed: Int) -> Int {
  let next = (seed * 1103515245 + 12345) % 2147483648
  if next < 0 { next + 2147483648 } else { next }
}

proc text_cell(cell: Union[Int, Float, Str, Bytes]?) -> Str {
  let anycell: Any = cell
  if anycell is Str { anycell } else if anycell is Int { f"{anycell}" } else if anycell is Float { f"{anycell}" } else if anycell == null { "NULL" } else { "bytes" }
}

proc file_u32(data: Bytes, at: Int) -> Int {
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

proc sqlite_text(path: Path, sql: Str) -> Result[Str] {
  let db = sqlite.open(path)?
  var out = ""
  match db.query(sql) {
    Ok(answer) => for row in answer.rows {
      for cell in row {
        out = out + text_cell(cell) + "\n"
      }
    },
    Err(error) => { out = "ERR:" + error.message + "\n" },
  }
  db.close()
  Ok(out)
}

proc our_text(path: Path, kind: Str) -> Result[Str] {
  match ours(path, kind) {
    Ok(lines) => {
      var out = ""
      for line in lines {
        out = out + line + "\n"
      }
      Ok(out)
    },
    Err(error) => Ok("ERR:" + error.message + "\n"),
  }
}

proc sqlite_ok(kind: Str, path: Path, sql: Str) -> Bool {
  match sqlite.open(path) {
    Err(_) => false,
    Ok(db) => {
      let outcome = db.query(sql)
      db.close()
      match outcome {
        Err(_) => false,
        Ok(result) => {
          var lines: List[Str] = []
          for row in result.rows {
            lines += [text_cell(row[0])]
          }
          if kind == "fk" {
            lines.len() == 0
          } else {
            lines.len() == 1 and lines[0] == "ok"
          }
        }
      }
    }
  }
}

pure our_ok(kind: Str, outcome: Result[List[Str], failure.DbError]) -> Bool {
  match outcome {
    Err(_) => false,
    Ok(lines) => {
      if kind == "fk" {
        lines.len() == 0
      } else {
        lines.len() == 1 and lines[0] == "ok"
      }
    }
  }
}

proc ours(path: Path, kind: Str) -> Result[List[Str], failure.DbError] {
  let snapshot = integrity.open_database(path)?
  if kind == "quick" {
    integrity.quick_check(snapshot, lim(100000), null, 100)
  } else if kind == "fk" {
    integrity.foreign_key_check(snapshot, lim(100000))
  } else {
    integrity.integrity_check(snapshot, lim(100000), null, 100)
  }
}

pure sql_for(kind: Str) -> Str {
  if kind == "fk" { "PRAGMA foreign_key_check" } else if kind == "quick" { "PRAGMA quick_check" } else { "PRAGMA integrity_check" }
}

proc agree_on(path: Path, kind: Str) -> Result[Bool, failure.DbError] {
  let oracle = sqlite_ok(kind, path, sql_for(kind))
  let produced = our_ok(kind, ours(path, kind))
  Ok(oracle == produced)
}

proc build_good(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute("CREATE TABLE parent(id INTEGER PRIMARY KEY, name TEXT NOT NULL)")?
  let _ = db.execute("CREATE TABLE t(id INTEGER PRIMARY KEY, code TEXT NOT NULL UNIQUE, amount INTEGER CHECK (amount >= 0), parent_id INTEGER REFERENCES parent(id))")?
  let _ = db.execute("CREATE INDEX t_amount ON t(amount)")?
  let _ = db.execute("CREATE TABLE u(key TEXT PRIMARY KEY, value INTEGER NOT NULL CHECK (value < 1000), CONSTRAINT u_positive CHECK (value > 0)) WITHOUT ROWID")?
  let _ = db.execute("CREATE INDEX u_value ON u(value)")?
  let _ = db.execute("INSERT INTO parent VALUES (1, 'one'), (2, 'two'), (3, 'three')")?
  for i in range(1, 61) {
    let _ = db.execute(f"INSERT INTO t VALUES ({i}, 'code{i}', {i % 17}, {1 + i % 3})")?
  }
  for i in range(1, 31) {
    let _ = db.execute(f"INSERT INTO u VALUES ('key{i}', {i})")?
  }
  let _ = db.execute("DELETE FROM t WHERE id % 10 = 0")?
  db.close()
  Ok(())
}

proc build_wide(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute("CREATE TABLE wide(id INTEGER PRIMARY KEY, body TEXT NOT NULL)")?
  let _ = db.execute("CREATE INDEX wide_body ON wide(body)")?
  for i in range(1, 80) {
    let text = "abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789"
    let _ = db.execute(f"INSERT INTO wide VALUES ({i}, '{text}{i}')")?
  }
  db.close()
  Ok(())
}

proc patched(raw: Bytes, offset: Int) -> Result[Bytes] {
  let original = raw.byte_at(offset) ?? 0
  let replacement = (original + 1 + (offset % 251)) % 256
  var octets: List[Int] = []
  for i in range(raw.len()) {
    if i == offset { octets += [replacement] } else { octets += [raw.byte_at(i) ?? 0] }
  }
  match bytes.from_ints(octets) {
    Ok(out) => Ok(out),
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
}

proc rewrite(path: Path, raw: Bytes) -> Result[Unit] {
  path.write(raw)?
  Ok(())
}

proc patched_at(raw: Bytes, offset: Int, replacement: Int) -> Result[Bytes] {
  var octets: List[Int] = []
  for i in range(raw.len()) {
    if i == offset { octets += [replacement] } else { octets += [raw.byte_at(i) ?? 0] }
  }
  match bytes.from_ints(octets) {
    Ok(out) => Ok(out),
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
}

proc sqlite_row_count(path: Path, sql: Str) -> Result[Int] {
  let db = sqlite.open(path)?
  var count = -1
  match db.query(sql) {
    Ok(answer) => { count = answer.rows.len() },
    Err(_) => {},
  }
  let _ = db.close()
  Ok(count)
}

## Returns Ok(true) when the expectation matches, Err when the checker caught a wrong expectation.
pure expectation_matches(expected_ok: Bool, actual_ok: Bool) -> Result[Unit, Str] {
  if expected_ok == actual_ok { Ok(()) } else { Err("expectation mismatch") }
}

proc check_clean(dir: Path) -> Result[Counts] {
  var checks = 0
  var good = 0
  let good_path = dir / "good.db"
  build_good(good_path)?
  let wide_path = dir / "wide.db"
  build_wide(wide_path)?
  for path in [good_path, wide_path] {
    for kind in ["full", "quick", "fk"] {
      let agreed = agree_on(path, kind)?
      assert agreed, f"{kind} agrees with SQLite on {path.name()}"
      let oracle = sqlite_ok(kind, path, sql_for(kind))
      assert oracle, f"SQLite reports ok for clean {path.name()} under {kind}"
      checks += 1
      if oracle { good += 1 }
    }
  }
  Ok(Counts(checks: checks, good: good, bad: 0))
}

proc check_corruptions(dir: Path, good_path: Path, corruptions: Int) -> Result[Counts] {
  let raw = good_path.read_bytes()?
  let size = raw.len()
  assert size > 1000, f"corruption target has {size} bytes"
  let corrupt_path = dir / "corrupt.db"
  let stride = 7919
  var checks = 0
  var good = 0
  var bad = 0
  for i in range(corruptions) {
    let offset = (i * stride + i / 7) % size
    let mutated = patched(raw, offset)?
    rewrite(corrupt_path, mutated)?
    for kind in ["full", "quick", "fk"] {
      let oracle = sqlite_ok(kind, corrupt_path, sql_for(kind))
      let produced = our_ok(kind, ours(corrupt_path, kind))
      if oracle != produced {
        print f"MISMATCH offset={offset} kind={kind} sqlite_ok={oracle} ours_ok={produced}"
      }
      assert oracle == produced, f"{kind} agrees with SQLite on corruption at byte {offset}"
      checks += 1
      if oracle { good += 1 } else { bad += 1 }
    }
  }
  Ok(Counts(checks: checks, good: good, bad: bad))
}

proc check_negative_control(dir: Path, good_path: Path) -> Result[Int] {
  let raw = good_path.read_bytes()?
  let corrupt_path = dir / "negative.db"
  let mutated = patched(raw, 100)?
  rewrite(corrupt_path, mutated)?
  let oracle = sqlite_ok("full", corrupt_path, "PRAGMA integrity_check")
  let produced = our_ok("full", ours(corrupt_path, "full"))
  assert !oracle, "SQLite reports corruption at byte 100"
  assert !produced, "our check reports corruption at byte 100"
  match expectation_matches(true, produced) {
    Ok(_) => { assert false, "a deliberately wrong expectation of ok must be caught" },
    Err(_) => {}
  }
  Ok(1)
}

proc check_constraints(dir: Path) -> Result[Counts] {
  let path = dir / "constraints.db"
  {
    let db = sqlite.open(path)?
    let statements = [
      "CREATE TABLE w(k TEXT PRIMARY KEY, v INT, u TEXT UNIQUE) WITHOUT ROWID",
      "INSERT INTO w VALUES ('a', 1, 'u1'), ('b', 2, NULL), ('c', 3, 'u3')",
      "CREATE TABLE t1(a INTEGER PRIMARY KEY, b TEXT UNIQUE) WITHOUT ROWID",
      "INSERT INTO t1 VALUES (1, 'x'), (2, 'y')",
      "CREATE TABLE d(x TEXT UNIQUE, y INT UNIQUE, PRIMARY KEY(x)) WITHOUT ROWID",
      "INSERT INTO d VALUES ('p', 10), ('q', 20)",
      "CREATE TABLE r1(x TEXT UNIQUE, y INT UNIQUE, PRIMARY KEY(x))",
      "INSERT INTO r1 VALUES ('p', 10), ('q', 20)",
      "CREATE TABLE r2(x TEXT, y INT, u INT UNIQUE, PRIMARY KEY(x, y), UNIQUE(u, y))",
      "INSERT INTO r2 VALUES ('a', 1, 5), ('b', 2, 6)",
      "CREATE TABLE r3(a INTEGER PRIMARY KEY DESC, b TEXT UNIQUE)",
      "INSERT INTO r3 VALUES (7, 'seven')",
    ]
    for statement in statements {
      let _ = db.execute(statement)?
    }
    db.close()
  }
  var checks = 0
  var good = 0
  for kind in ["full", "quick", "fk"] {
    let agreed = agree_on(path, kind)?
    assert agreed, f"{kind} agrees with SQLite on the constraint autoindex fixture"
    let oracle = sqlite_ok(kind, path, sql_for(kind))
    assert oracle, f"SQLite reports ok on the constraint autoindex fixture under {kind}"
    checks += 1
    if oracle { good += 1 }
  }
  Ok(Counts(checks: checks, good: good, bad: 0))
}

proc check_scoping(dir: Path) -> Result[Counts] {
  let path = dir / "scoped.db"
  let corrupt = dir / "scoped_corrupt.db"
  let _ = path.remove()
  let _ = corrupt.remove()
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute("CREATE TABLE a(id INTEGER PRIMARY KEY, x TEXT NOT NULL, u TEXT UNIQUE)")?
  let _ = db.execute("CREATE INDEX a_x ON a(x)")?
  let _ = db.execute("CREATE TABLE b(id INTEGER PRIMARY KEY, y TEXT NOT NULL, z INT CHECK(z >= 0))")?
  let _ = db.execute("CREATE INDEX b_y ON b(y)")?
  let _ = db.execute("CREATE VIEW va AS SELECT id, x FROM a")?
  let _ = db.execute("CREATE VIEW vb AS SELECT id, y FROM b")?
  for i in range(1, 16) {
    let _ = db.execute(f"INSERT INTO a VALUES ({i}, 'ax{i}', 'u{i}')")?
  }
  for i in range(1, 26) {
    let _ = db.execute(f"INSERT INTO b VALUES ({i}, 'by{i}', {i})")?
  }
  let answer = db.query("SELECT rootpage FROM sqlite_schema WHERE type = 'table' AND name = 'b'")?
  let _ = db.close()
  var root = 0
  if answer.rows.len() > 0 {
    let dynamic: Any = answer.rows[0][0]
    if dynamic is Int { root = dynamic }
  }
  assert root > 1, "b has a root page"
  let raw = path.read_bytes()?
  let mutated = patched_at(raw, (root - 1) * 512 + 8, 255)?
  rewrite(corrupt, mutated)?
  let snapshot = integrity.open_database(corrupt)?
  var checks = 0
  var good = 0
  var bad = 0
  for quick in [false, true] {
    let outcome = if quick { integrity.quick_check(snapshot, lim(100000), "a", 100) } else { integrity.integrity_check(snapshot, lim(100000), "a", 100) }
    assert our_ok("full", outcome), "scoped intact table a is ok"
    let upper = if quick { integrity.quick_check(snapshot, lim(100000), "A", 100) } else { integrity.integrity_check(snapshot, lim(100000), "A", 100) }
    assert our_ok("full", upper), "scoped intact table A is ok"
    let bad_outcome = if quick { integrity.quick_check(snapshot, lim(100000), "b", 100) } else { integrity.integrity_check(snapshot, lim(100000), "b", 100) }
    assert !our_ok("full", bad_outcome), "scoped corrupt table b is not ok"
    let sql = if quick { "PRAGMA quick_check(a)" } else { "PRAGMA integrity_check(a)" }
    assert sqlite_ok("full", corrupt, sql), "SQLite scoped intact table a is ok"
    let sql_b = if quick { "PRAGMA quick_check(b)" } else { "PRAGMA integrity_check(b)" }
    assert !sqlite_ok("full", corrupt, sql_b), "SQLite scoped corrupt table b is not ok"
    checks += 4
    good += 2
    bad += 2
  }
  let full = integrity.integrity_check(snapshot, lim(100000), null, 100)
  assert !our_ok("full", full), "full check sees corrupt b"
  assert !sqlite_ok("full", corrupt, "PRAGMA integrity_check"), "SQLite full check sees corrupt b"
  match integrity.integrity_check(snapshot, lim(100000), "nope", 100) {
    Err(failure.DbError.Sql {message}) => { assert message == "no such table: nope", "unknown table message" },
    else => { assert false, "unknown table fails closed" },
  }
  checks += 3
  bad += 3
  Ok(Counts(checks: checks, good: good, bad: bad))
}

proc build_auto(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA page_size=512")?
  let _ = db.execute("PRAGMA auto_vacuum=INCREMENTAL")?
  let _ = db.execute("CREATE TABLE a(id INTEGER PRIMARY KEY, v TEXT)")?
  let _ = db.execute("CREATE INDEX a_v ON a(v)")?
  for i in range(1, 81) {
    let _ = db.execute(f"INSERT INTO a VALUES ({i}, 'value-{i}-abcdefghijklmnopqrstuvwxyz')")?
  }
  let _ = db.execute("CREATE TABLE b(x INTEGER PRIMARY KEY, y BLOB)")?
  for i in range(1, 9) {
    let _ = db.execute(f"INSERT INTO b VALUES ({i}, zeroblob(2000))")?
  }
  let _ = db.execute("DELETE FROM b WHERE x >= 5")?
  db.close()
  Ok(())
}

proc map_entries(snapshot: cpage.Snapshot) -> Result[List[MapEntry]] {
  let usable = snapshot.format.usable_size
  let page_size = snapshot.format.page_size
  var out: List[MapEntry] = []
  for number in range(2, snapshot.page_count + 1) {
    if pagecodec.is_pointer_map_page(usable, page_size, number) { continue }
    let map_page = pagecodec.pointer_map_page(usable, page_size, number)
    let offset = 5 * (number - map_page - 1)
    let image = source.read_page(snapshot, map_page)?
    let kind = image.byte_at(offset) ?? 0
    let parent = file_u32(image, offset + 1)
    out += [MapEntry(page_number: number, map_page: map_page, offset: offset, kind: kind, parent: parent)]
  }
  Ok(out)
}

proc compare_auto_rejects(dir: Path, mutated: Bytes, expected: Str, label: Str) -> Result[Int] {
  let path = dir / "auto_corrupt.db"
  rewrite(path, mutated)?
  assert !sqlite_ok("full", path, "PRAGMA integrity_check"), f"SQLite rejects {label}"
  assert !our_ok("full", ours(path, "full")), f"our integrity_check rejects {label}"
  let oracle_full = sqlite_text(path, "PRAGMA integrity_check")?
  assert oracle_full.find(expected) != null, f"SQLite reports {expected} for {label}: {oracle_full}"
  let our_full = our_text(path, "full")?
  assert our_full.find(expected) != null, f"our check reports {expected} for {label}: {our_full}"
  assert !sqlite_ok("quick", path, "PRAGMA quick_check"), f"SQLite quick_check rejects {label}"
  assert !our_ok("quick", ours(path, "quick")), f"our quick_check rejects {label}"
  Ok(6)
}

proc check_auto_ptrmap(dir: Path, path: Path) -> Result[Counts] {
  let raw = path.read_bytes()?
  let snapshot = integrity.open_database(path)?
  let entries = map_entries(snapshot)?
  let page_size = snapshot.format.page_size
  var counts: Map[Int] = {}
  for entry in entries {
    let key = f"{entry.kind}"
    counts[key] = (counts.get(key) ?? 0) + 1
  }
  for kind in [1, 2, 3, 4, 5] {
    assert (counts.get(f"{kind}") ?? 0) > 0, f"the auto-vacuum fixture has pointer-map entries of kind {kind}"
  }
  var checks = 0
  var bad = 0
  var seen: Map[Bool] = {}
  for entry in entries {
    if entry.kind < 1 or entry.kind > 5 { continue }
    let tag = f"{entry.kind}"
    if seen.get(tag) is Ok(_) { continue }
    seen[tag] = true
    let file_offset = (entry.map_page - 1) * page_size + entry.offset
    let new_kind = (entry.kind % 5) + 1
    let wrong_kind = patched_at(raw, file_offset, new_kind)?
    let expected_kind = f"Bad ptr map entry key={entry.page_number} expected=({entry.kind},{entry.parent}) got=({new_kind},{entry.parent})"
    let count_kind = compare_auto_rejects(dir, wrong_kind, expected_kind, f"pointer-map kind {entry.kind} to {new_kind} on page {entry.page_number}")?
    checks += count_kind
    bad += count_kind
    let invalid_kind = patched_at(raw, file_offset, 9)?
    let expected_invalid = f"Failed to read ptrmap key={entry.page_number}"
    let count_invalid = compare_auto_rejects(dir, invalid_kind, expected_invalid, f"pointer-map invalid kind on page {entry.page_number}")?
    checks += count_invalid
    bad += count_invalid
    let new_parent = entry.parent + 1
    let wrong_parent = patched_u32(raw, file_offset + 1, new_parent)?
    let expected_parent = f"Bad ptr map entry key={entry.page_number} expected=({entry.kind},{entry.parent}) got=({entry.kind},{new_parent})"
    let count_parent = compare_auto_rejects(dir, wrong_parent, expected_parent, f"pointer-map parent on page {entry.page_number}")?
    checks += count_parent
    bad += count_parent
  }
  Ok(Counts(checks: checks, good: 0, bad: bad))
}

proc check_auto_header(dir: Path, path: Path) -> Result[Counts] {
  let raw = path.read_bytes()?
  let decoded = header.decode(raw[..100])?
  let corrupt = dir / "auto_header.db"
  var checks = 0
  var bad = 0
  let largest = decoded.largest_root_page
  assert largest > 1, f"the auto-vacuum fixture records largest root page {largest}"
  let bumped = patched_u32(raw, 52, largest + 1)?
  rewrite(corrupt, bumped)?
  let expected_root = f"max rootpage ({largest}) disagrees with header ({largest + 1})"
  assert !sqlite_ok("full", corrupt, "PRAGMA integrity_check"), "SQLite rejects a largest-root-page header that disagrees with the schema"
  assert !our_ok("full", ours(corrupt, "full")), "our check rejects a largest-root-page header that disagrees with the schema"
  let oracle_root = sqlite_text(corrupt, "PRAGMA integrity_check")?
  assert oracle_root.find(expected_root) != null, f"SQLite reports {expected_root}: {oracle_root}"
  let our_root = our_text(corrupt, "full")?
  assert our_root.find(expected_root) != null, f"our check reports {expected_root}: {our_root}"
  assert !our_ok("quick", ours(corrupt, "quick")), "our quick_check rejects the largest-root-page mismatch"
  assert !sqlite_ok("quick", corrupt, "PRAGMA quick_check"), "SQLite quick_check rejects the largest-root-page mismatch"
  checks += 4
  bad += 4
  let zeroed = patched_u32(raw, 52, 0)?
  let incremented = patched_u32(zeroed, 64, 1)?
  rewrite(corrupt, incremented)?
  let expected_flag = "incremental_vacuum enabled with a max rootpage of zero"
  assert !sqlite_ok("full", corrupt, "PRAGMA integrity_check"), "SQLite rejects the incremental flag with a zero largest root page"
  assert !our_ok("full", ours(corrupt, "full")), "our check rejects the incremental flag with a zero largest root page"
  let oracle_flag = sqlite_text(corrupt, "PRAGMA integrity_check")?
  assert oracle_flag.find(expected_flag) != null, f"SQLite reports {expected_flag}: {oracle_flag}"
  let our_flag = our_text(corrupt, "full")?
  assert our_flag.find(expected_flag) != null, f"our check reports {expected_flag}: {our_flag}"
  assert !our_ok("quick", ours(corrupt, "quick")), "our quick_check rejects the incremental flag with a zero largest root page"
  assert !sqlite_ok("quick", corrupt, "PRAGMA quick_check"), "SQLite quick_check rejects the incremental flag with a zero largest root page"
  checks += 4
  bad += 4
  Ok(Counts(checks: checks, good: 0, bad: bad))
}

proc check_auto_scoped(dir: Path, path: Path) -> Result[Counts] {
  let raw = path.read_bytes()?
  let db = sqlite.open(path)?
  let roots = db.query("SELECT rootpage FROM sqlite_schema WHERE name = 'a'")?
  db.close()
  var root = 0
  if roots.rows.len() > 0 {
    let anyroot: Any = roots.rows[0][0]
    if anyroot is Int { root = anyroot }
  }
  assert root > 1, f"table a has root page {root}"
  let snapshot = integrity.open_database(path)?
  let map_page = pagecodec.pointer_map_page(snapshot.format.usable_size, snapshot.format.page_size, root)
  let offset = 5 * (root - map_page - 1)
  let file_offset = (map_page - 1) * snapshot.format.page_size + offset
  let original = raw.byte_at(file_offset) ?? 0
  let replacement = (original % 5) + 1
  let corrupt = dir / "auto_scoped.db"
  rewrite(corrupt, patched_at(raw, file_offset, replacement)?)?
  assert !sqlite_ok("full", corrupt, "PRAGMA integrity_check"), "SQLite full check rejects the corrupted root pointer-map entry"
  assert !our_ok("full", ours(corrupt, "full")), "our full check rejects the corrupted root pointer-map entry"
  let corrupt_snapshot = integrity.open_database(corrupt)?
  for quick in [false, true] {
    let sql = if quick { "PRAGMA quick_check(a)" } else { "PRAGMA integrity_check(a)" }
    assert sqlite_ok("full", corrupt, sql), f"SQLite scoped check {sql} accepts a table whose root pointer-map entry is bad"
    let outcome = if quick { integrity.quick_check(corrupt_snapshot, lim(100000), "a", 100) } else { integrity.integrity_check(corrupt_snapshot, lim(100000), "a", 100) }
    assert our_ok("full", outcome), f"our scoped check {sql} accepts a table whose root pointer-map entry is bad"
  }
  Ok(Counts(checks: 4, good: 4, bad: 0))
}

proc check_auto(dir: Path) -> Result[Counts] {
  let path = dir / "auto.db"
  let _ = path.remove()
  build_auto(path)?
  var checks = 0
  var good = 0
  for kind in ["full", "quick"] {
    let agreed = agree_on(path, kind)?
    assert agreed, f"{kind} agrees with SQLite on the auto-vacuum fixture"
    let oracle = sqlite_ok(kind, path, sql_for(kind))
    assert oracle, f"SQLite reports ok for the clean auto-vacuum fixture under {kind}"
    checks += 1
    if oracle { good += 1 }
  }
  let ptr = check_auto_ptrmap(dir, path)?
  let head = check_auto_header(dir, path)?
  let scoped = check_auto_scoped(dir, path)?
  Ok(Counts(checks: checks + ptr.checks + head.checks + scoped.checks, good: good + scoped.good, bad: ptr.bad + head.bad))
}

proc check_limits(dir: Path, good_path: Path) -> Result[Counts] {
  let path = dir / "limits.db"
  let offset = 5485
  let raw = good_path.read_bytes()?
  let mutated = patched(raw, offset)?
  rewrite(path, mutated)?
  let snapshot = integrity.open_database(path)?
  let all = integrity.integrity_check(snapshot, lim(100000), null, 100)?
  assert all.len() == 2, f"expected two problems, got {all.len()}"
  var saw_ok = false
  for line in all {
    if line == "ok" { saw_ok = true }
  }
  assert !saw_ok, "corrupted database is not ok"
  let one = integrity.integrity_check(snapshot, lim(100000), null, 1)?
  assert one.len() == 1 and one[0] != "ok", "limit 1 returns one problem"
  let two = integrity.integrity_check(snapshot, lim(100000), null, 2)?
  assert two.len() == 2, "limit 2 returns both problems"
  let zero = integrity.integrity_check(snapshot, lim(100000), null, 0)?
  assert zero.len() == 2, "limit 0 uses the default"
  let negative = integrity.integrity_check(snapshot, lim(100000), null, -5)?
  assert negative.len() == 2, "negative limit uses the default"
  let quick_one = integrity.quick_check(snapshot, lim(100000), null, 1)?
  assert quick_one.len() == 1, "quick_check limit is honored"
  assert !(quick_one.len() == 1 and quick_one[0] == "ok"), "quick_check limit carries a problem"
  assert !sqlite_ok("full", path, "PRAGMA integrity_check"), "SQLite rejects the corrupted database"
  assert sqlite_row_count(path, "PRAGMA integrity_check(1)")? == 1, "SQLite honors limit 1"
  assert sqlite_row_count(path, "PRAGMA quick_check(1)")? == 1, "SQLite quick_check honors limit 1"
  Ok(Counts(checks: 10, good: 0, bad: 10))
}

proc main() {
  let base = p".work/tmp"
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  let clean = check_clean(dir)?
  let constraints = check_constraints(dir)?
  let auto = check_auto(dir)?
  let good_path = dir / "good.db"
  let corrupt = check_corruptions(dir, good_path, 240)?
  let scoping = check_scoping(dir)?
  let limits = check_limits(dir, good_path)?
  let negative = check_negative_control(dir, good_path)?
  let total = clean.checks + constraints.checks + auto.checks + corrupt.checks + scoping.checks + limits.checks
  assert total >= 200, f"at least 200 comparisons ran, got {total}"
  assert corrupt.bad > 0, "at least one corruption is rejected"
  assert corrupt.good > 0, "some corruptions are tolerated by both"
  print f"reference comparisons={total} good={clean.good + constraints.good + auto.good + corrupt.good + scoping.good} bad={auto.bad + corrupt.bad + scoping.bad + limits.bad} tolerated={corrupt.good} scoping={scoping.checks} limits={limits.checks} auto={auto.checks} negative_controls={negative} disagreements=0"
}
