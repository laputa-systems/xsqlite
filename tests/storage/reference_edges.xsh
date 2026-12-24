use src.contracts.failure
use src.contracts.value
use src.storage.codec.header
use src.storage.codec.page
use src.storage.codec.record

type Patch = {name: Str, bytes: List[List[Int]], codec: Str, sqlite: Str}

pure shown(cell: Union[Int, Float, Str, Bytes]?) -> Str {
  let any: Any = cell
  if any is Int { f"{any}" } else if any is Str { any } else { "other" }
}

pure verdict(result: Result[header.DbHeader, failure.DbError]) -> Str {
  match result {
    Ok(_) => "accepts"
    Err(failure.DbError.NotADatabase {..}) => "NotADatabase"
    Err(failure.DbError.Corrupt {..}) => "Corrupt"
    Err(failure.DbError.Unsupported {..}) => "Unsupported"
    Err(_) => "other"
  }
}

proc ask(path: Path, sql: Str) -> Str {
  match sqlite.open(path) {
    Err(error) => error.message
    Ok(db) => {
      defer { db.close() }
      match db.query(sql) {
        Err(error) => error.message
        Ok(result) => shown(result.rows[0][0])
      }
    }
  }
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?

  let schemaless = dir / "schemaless.db"
  {
    let db = sqlite.open(schemaless)?
    defer { db.close() }
    let _ = db.execute("PRAGMA user_version=5")?
  }
  let bare = header.decode(schemaless.read_bytes()?)?
  assert bare.user_version == 5 and bare.schema_format == 0 and bare.text_encoding == 0, "a database without a schema decodes"

  let original = dir / "original.db"
  {
    let db = sqlite.open(original)?
    defer { db.close() }
    let _ = db.execute("PRAGMA page_size=512")?
    let _ = db.execute("CREATE TABLE t(a PRIMARY KEY) WITHOUT ROWID")?
    let _ = db.execute("INSERT INTO t VALUES (0),(1)")?
    let _ = db.execute("CREATE TABLE r(x)")?
    let _ = db.execute("INSERT INTO r VALUES (1.5)")?
  }
  let whole = original.read_bytes()?

  let leaf = page.decode(whole[512..1024], 2, 512)?
  assert leaf.cells.len() == 2, "both three-byte cells decode"
  let rebuilt = page.encode(page.PageContent(kind: leaf.kind, cells: leaf.cells, right_child: leaf.right_child), 2, 512, 512, null)?
  let packed = dir / "packed.db"
  packed.write(whole)?
  let _ = bytes.write_at(packed, offset: 512, data: rebuilt, regular: true)?
  assert ask(packed, "PRAGMA integrity_check") == "ok", "SQLite accepts re-encoded three-byte cells"
  assert ask(packed, "SELECT sum(a) FROM t") == "1", "SQLite reads re-encoded three-byte cells"

  let real_page = page.decode(whole[1024..1536], 3, 512)?
  match real_page.cells[0] {
    page.TableLeaf(cell) => { assert cell.local_payload.hex() == "02073ff8000000000000", "the real is the last cell on page 3" }
    else => { assert false, "page 3 is a table leaf" }
  }
  let nan = dir / "nan.db"
  nan.write(whole)?
  let _ = bytes.write_at(nan, offset: 1536 - 8, data: bytes.from_ints([127, 248, 0, 0, 0, 0, 0, 0])?, regular: true)?
  assert ask(nan, "SELECT typeof(x) FROM r") == "null", "SQLite reads a stored NaN as NULL"
  let nan_values = record.decode(bytes.from_ints([2, 7, 127, 248, 0, 0, 0, 0, 0, 0])?)?
  let nan_is_null = match nan_values[0] {
    value.SqlNull => true
    else => false
  }
  assert nan_is_null, "the codec reads a stored NaN as NULL"

  let not_a_database = "sqlite.query: Error code 26: file is not a database: file is not a database"
  let patches = [
    Patch(name: "page size", bytes: [[16, 3]], codec: "NotADatabase", sqlite: not_a_database),
    Patch(name: "write version 0", bytes: [[18, 0]], codec: "accepts", sqlite: "1"),
    Patch(name: "write version 3", bytes: [[18, 3]], codec: "accepts", sqlite: "1"),
    Patch(name: "read version 0", bytes: [[19, 0]], codec: "accepts", sqlite: "1"),
    Patch(name: "read version 3", bytes: [[19, 3]], codec: "NotADatabase", sqlite: not_a_database),
    Patch(name: "usable size", bytes: [[20, 100]], codec: "NotADatabase", sqlite: not_a_database),
    Patch(name: "payload fraction", bytes: [[21, 65]], codec: "NotADatabase", sqlite: not_a_database),
    Patch(name: "schema format 0", bytes: [[47, 0]], codec: "accepts", sqlite: "1"),
    Patch(name: "schema format 5", bytes: [[47, 5]], codec: "Unsupported", sqlite: "sqlite.query: Error code 1: SQL logic error: unsupported file format"),
    Patch(name: "text encoding 0", bytes: [[59, 0]], codec: "accepts", sqlite: "1"),
    Patch(name: "incremental vacuum 7", bytes: [[67, 7]], codec: "accepts", sqlite: "1"),
    Patch(name: "reserved byte", bytes: [[72, 1]], codec: "Unsupported", sqlite: "1"),
  ]
  for patch in patches {
    let path = dir / "patched.db"
    path.write(whole)?
    for change in patch.bytes {
      let _ = bytes.write_at(path, offset: change[0], data: bytes.from_ints([change[1]])?, regular: true)?
    }
    let codec = verdict(header.decode(path.read_bytes()?))
    let reference = ask(path, "SELECT count(*) FROM r")
    assert codec == patch.codec, f"{patch.name}: codec gives {codec}, expected {patch.codec}"
    assert reference == patch.sqlite, f"{patch.name}: SQLite gives {reference}"
  }
  print f"reference edges ok: {patches.len()} header patches"
}
