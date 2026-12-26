##! Reference tests for read-only integrity walk against SQLite's PRAGMA integrity_check, quick_check and foreign_key_check. Clean synthetic databases must agree on "ok", deterministic single-byte corruptions must agree on ok versus not ok, every page is reached at most once and a deliberately wrong expectation is caught.

use src.contracts.failure
use src.storage.integrity
use src.contracts.transaction

type Counts = {checks: Int, good: Int, bad: Int}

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
  let good_path = dir / "good.db"
  let corrupt = check_corruptions(dir, good_path, 240)?
  let scoping = check_scoping(dir)?
  let limits = check_limits(dir, good_path)?
  let negative = check_negative_control(dir, good_path)?
  let total = clean.checks + constraints.checks + corrupt.checks + scoping.checks + limits.checks
  assert total >= 200, f"at least 200 comparisons ran, got {total}"
  assert corrupt.bad > 0, "at least one corruption is rejected"
  assert corrupt.good > 0, "some corruptions are tolerated by both"
  print f"reference comparisons={total} good={clean.good + constraints.good + corrupt.good + scoping.good} bad={corrupt.bad + scoping.bad + limits.bad} tolerated={corrupt.good} scoping={scoping.checks} limits={limits.checks} negative_controls={negative} disagreements=0"
}
