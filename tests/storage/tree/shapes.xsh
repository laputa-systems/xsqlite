use src.contracts.value
use src.contracts.page as cpage
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.tree.index
use src.storage.tree.source
use src.storage.tree.table
use src.storage.tree.types as tree

pure text(cell: Union[Int, Float, Str, Bytes]?) -> Str {
  let any: Any = cell
  if any is Str { any } else if any is Int { f"{any}" } else { "" }
}
pure number(cell: Union[Int, Float, Str, Bytes]?) -> Int {
  let any: Any = cell
  if any is Int { any } else { 0 }
}
pure shown_cell(cell: Union[Int, Float, Str, Bytes]?) -> Str {
  let any: Any = cell
  if any == null { "null" } else if any is Int { f"n{any}" } else if any is Float { f"n{any}".replace(".0", with: "") } else if any is Str { "t" + any } else if any is Bytes { "b" + any.hex() } else { "?" }
}
pure shown_value(item: value.Value) -> Str {
  match item {
    value.SqlNull => "null"
    value.SqlInt(n) => f"n{n}"
    value.SqlReal(n) => f"n{n}".replace(".0", with: "")
    value.SqlText(t) => "t" + t.decode_lossy()
    value.SqlBlob(b) => "b" + b.hex()
  }
}
proc walk(path: Path) -> Result[Int] {
  let snapshot = source.open_quiescent(path)?
  let db = sqlite.open(path)?
  defer { db.close() }
  var tables = 0
  var indexes = 0
  var compared = 0
  var bad = 0
  for row in db.query("SELECT name, rootpage, (SELECT wr FROM pragma_table_list(s.name) WHERE schema='main') FROM sqlite_schema s WHERE type='table' AND rootpage > 0")?.rows {
    let name = text(row[0])
    tables += 1
    if number(row[2]) == 0 {
      var ids: List[Int] = []
      for item in table.scan(snapshot, number(row[1]), tree.Forward, null, 100000000) {
        let _ = record.decode(item.record)?
        ids += [item.rowid]
      }
      let want = [number(r[0]) for r in db.query(f"SELECT _rowid_ FROM \"{name}\" ORDER BY 1")?.rows]
      compared += ids.len()
      if ids != want { bad += 1; print f"TABLE {name} {ids.len()} {want.len()}" }
      for start in [0, 1, 2, 3, -5, 1000000] {
        var got: List[Int] = []
        for item in table.scan(snapshot, number(row[1]), tree.Forward, start, 100000000) { got += [item.rowid] }
        var back: List[Int] = []
        for item in table.scan(snapshot, number(row[1]), tree.Backward, start, 100000000) { back += [item.rowid] }
        let up = [number(r[0]) for r in db.query(f"SELECT _rowid_ FROM \"{name}\" WHERE _rowid_ >= {start} ORDER BY 1")?.rows]
        let down = [number(r[0]) for r in db.query(f"SELECT _rowid_ FROM \"{name}\" WHERE _rowid_ <= {start} ORDER BY 1 DESC")?.rows]
        if got != up or back != down { bad += 1; print f"START {name} {start}" }
      }
    }
    for ix in db.query(f"SELECT l.name, l.partial, s.rootpage FROM pragma_index_list('{name}') l LEFT JOIN sqlite_schema s ON s.name=l.name")?.rows {
      let index_name = text(ix[0])
      let root = if number(ix[2]) > 0 { number(ix[2]) } else { number(row[1]) }
      var keys: List[ordering.KeyPart] = []
      var columns: List[Str] = []
      var order: List[Str] = []
      var plain = number(ix[1]) == 0
      for part in db.query(f"SELECT cid, name, \"desc\", coll, key FROM pragma_index_xinfo('{index_name}') ORDER BY seqno")?.rows {
        let coll = text(part[3])
        let is_key = number(part[4]) == 1 or number(ix[2]) > 0
        let column = if number(part[0]) == -1 { "_rowid_" } else { "\"" + text(part[1]) + "\"" }
        if number(part[0]) == -2 { plain = false }
        columns += [column]
        if is_key {
          keys += [ordering.KeyPart(collation: if coll == "NOCASE" { value.NoCase } else if coll == "RTRIM" { value.RTrim } else { value.Binary }, descending: number(part[2]) == 1)]
          order += [column + " COLLATE " + coll + (if number(part[2]) == 1 { " DESC" } else { "" })]
        }
      }
      indexes += 1
      var got: List[Str] = []
      for entry in index.scan(snapshot, root, keys, tree.Forward, 100000000) { got += [[shown_value(v) for v in entry.values].join("|")] }
      compared += got.len()
      if plain {
        let want = [[shown_cell(c) for c in r].join("|") for r in db.query("SELECT " + columns.join(",") + f" FROM \"{name}\" ORDER BY " + order.join(","))?.rows]
        if got != want { bad += 1; print f"INDEX {index_name} got={got.len()} want={want.len()}" }
      }
    }
  }
  assert tables == 2 and indexes == 6 and compared > 20000, f"covered {tables} tables, {indexes} indexes and {compared} entries"
  print f"tables={tables} indexes={indexes} entries={compared} disagreements={bad}"
  bad
}
proc build(path: Path) {
  let db = sqlite.open(path)?
  defer { db.close() }
  for sql in [
    "PRAGMA page_size=1024",
    "CREATE TABLE t(a, b COLLATE RTRIM, c)",
    "CREATE INDEX i1 ON t(a, b DESC)",
    "CREATE INDEX i2 ON t(b, a) WHERE a IS NOT NULL",
    "CREATE INDEX i3 ON t(a + 1)",
    "CREATE UNIQUE INDEX i4 ON t(c)",
    "CREATE TABLE w(x REAL, y TEXT COLLATE NOCASE, z, PRIMARY KEY(y DESC, x)) WITHOUT ROWID",
    "CREATE INDEX wi ON w(z)",
    "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 4000) INSERT INTO t SELECT CASE i % 5 WHEN 0 THEN NULL WHEN 1 THEN i WHEN 2 THEN i / 7.0 WHEN 3 THEN 'k' || (i % 50) ELSE zeroblob(i % 30) END, 'v' || (i % 9) || substr('    ', 1, i % 4), CASE WHEN i % 3 THEN NULL ELSE i END FROM n",
    "INSERT INTO w SELECT rowid / 2.0, 'Key' || rowid, a FROM t",
    "DELETE FROM t WHERE rowid % 11 = 0",
    "ALTER TABLE t ADD COLUMN d DEFAULT 5",
  ] {
    let _ = db.execute(sql)?
  }
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let path = root.host_path()? / "shapes.db"
  build(path)?
  let bad = walk(path)?
  assert bad == 0, f"{bad} trees disagree with SQLite"
  print "shapes ok"
}
