use src.contracts.connection
use src.contracts.failure
use src.contracts.session
use src.contracts.value

type Pages = {numbers: Map[Int]}

proc checked(index: Int, fail_at: Int) -> Result[Int, failure.DbError] {
  if index == fail_at { return Err(failure.DbError.Corrupt(page: index, message: "bad page")) }
  Ok(index)
}

stream rows(lock_path: Path, count: Int, fail_at: Int) {
  let lock = fs.lock(lock_path)?
  for index in range(count) {
    let number = checked(index, fail_at)?
    yield [value.SqlInt(number)]
  }
}

proc open_cursor(lock_path: Path, count: Int, fail_at: Int) -> Result[connection.Cursor] {
  connection.Cursor(columns: ["n"], rows: rows(lock_path, count, fail_at))
}

proc pull(cursor: connection.Cursor, limit: Int) -> Result[Int] {
  var seen = 0
  for _ in cursor.rows {
    seen += 1
    if seen == limit { break }
  }
  seen
}

stream numbers(pages: Pages) {
  for name in ["1", "2"] { yield pages.numbers[name] }
}

proc borrow(held: session.Session) -> Result[Int] {
  let copy = held
  copy.database.identity()?.ino
}

test a_cursor_yields_without_building_the_result { |_|
  tempdir dir {
    let cursor = open_cursor(dir / "read.lock", 1000000000000, -1)?
    assert pull(cursor, 3)? == 3, "three rows of a huge result are read"
    assert fs.lock(dir / "read.lock", nonblocking: true) is Ok(_), "stopping early releases the read lock"
  }
}

test a_cursor_reports_a_typed_failure { |_|
  tempdir dir {
    let cursor = open_cursor(dir / "read.lock", 10, 2)?
    let outcome = pull(cursor, 10)
    assert outcome is Err(failure.DbError.Corrupt {..}), "a failure while pulling keeps its type"
  }
}

test a_cursor_reads_the_snapshot_it_started_with { |_|
  var pages = Pages(numbers: {"1": 10, "2": 20})
  let started = numbers(pages)
  pages.numbers["2"] = 99
  assert started.collect() == [10, 20], "a later change is invisible to a started cursor"
  assert numbers(pages).collect() == [10, 99], "a new cursor sees the change"
}

test a_borrowed_session_stays_owned_by_its_opener { |_|
  tempdir dir {
    let path = dir / "db"
    let file = fs.open_file(path, create: true)?
    let held = session.Session(path:, database: file, wal_index: null)
    let first = borrow(held)?
    assert borrow(held)? == first, "borrowing twice reaches the same descriptor"
    let copy = held
    copy.database.close()?
    assert held.database.close() is Err(_), "a copy is the same handle, so it cannot be closed twice"
    assert held.database.size() is Err(_), "a closed handle refuses further use through any alias"
  }
}
