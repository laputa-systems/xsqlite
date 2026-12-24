use src.contracts.failure
use src.contracts.value
use src.storage.codec.header
use src.storage.codec.page
use src.storage.codec.record
use src.storage.codec.ordering

type Row = {rowid: Int, values: List[value.Value]}
type MasterEntry = {name: Str, kind: Str, root: Int}
type IndexSpec = {name: Str, root: Int, keys: List[ordering.KeyPart]}
type TableScan = {rows: List[Row], leaf_pages: List[Int]}

pure sql_cell_value(cell: Union[Int, Float, Str, Bytes]?) -> value.Value {
  let anycell: Any = cell
  if anycell == null {
    value.SqlNull
  } else if anycell is Int {
    value.SqlInt(anycell)
  } else if anycell is Float {
    value.SqlReal(anycell)
  } else if anycell is Str {
    value.SqlText(bytes.from_text(anycell))
  } else if anycell is Bytes {
    value.SqlBlob(anycell)
  } else {
    value.SqlNull
  }
}

pure is_ok_cell(cell: Union[Int, Float, Str, Bytes]?) -> Bool {
  let anycell: Any = cell
  if anycell is Str {
    anycell == "ok"
  } else {
    false
  }
}

proc read_page(path: Path, page_number: Int, page_size: Int) -> Result[Bytes, failure.DbError] {
  match bytes.read_at(path, offset: (page_number - 1) * page_size, length: page_size, regular: true) {
    Ok(data) => Ok(data)
    Err(error) => Err(failure.DbError.Io(operation: "read page", message: error.message))
  }
}

proc assemble_payload(path: Path, page_number: Int, page_size: Int, usable_size: Int, local_payload: Bytes, payload_size: Int, overflow_page: Int?, page_count: Int) -> Result[Bytes, failure.DbError] {
  if payload_size < 0 {
    return Err(failure.DbError.Corrupt(page: page_number, message: "negative payload size"))
  }
  if local_payload.len() > payload_size {
    return Err(failure.DbError.Corrupt(page: page_number, message: "local payload exceeds declared payload size"))
  }
  var out: List[Int] = []
  for byte in local_payload {
    out += [byte]
  }
  var next_page = overflow_page
  var steps = 0
  while out.len() < payload_size {
    if next_page == null {
      return Err(failure.DbError.Corrupt(page: page_number, message: "overflow chain is shorter than the payload"))
    }
    let current = next_page ?? 0
    if current <= 0 {
      return Err(failure.DbError.Corrupt(page: page_number, message: "overflow page number is not positive"))
    }
    steps += 1
    if steps > page_count {
      return Err(failure.DbError.Corrupt(page: page_number, message: "overflow chain exceeds the database page count"))
    }
    let image = read_page(path, current, page_size)?
    let link = page.decode_overflow_page(image, current, usable_size)?
    let remaining = payload_size - out.len()
    let take = if link.data.len() < remaining { link.data.len() } else { remaining }
    for j in range(take) {
      out += [link.data.byte_at(j) ?? 0]
    }
    if link.next_page == 0 {
      next_page = null
    } else {
      next_page = link.next_page
    }
  }
  match bytes.from_ints(out) {
    Ok(buffer) => Ok(buffer)
    Err(error) => Err(failure.DbError.Misuse(message: error.message))
  }
}

proc scan_table(path: Path, root: Int, page_size: Int, usable_size: Int, page_count: Int) -> Result[TableScan, failure.DbError] {
  var rows: List[Row] = []
  var leaf_pages: List[Int] = []
  var stack: List[Int] = [root]
  var visited = 0
  while stack.len() > 0 {
    let page_number = stack[stack.len() - 1]
    stack = stack[..stack.len() - 1]
    if page_number <= 0 or page_number > page_count {
      return Err(failure.DbError.Corrupt(page: page_number, message: "table child page is outside the database"))
    }
    visited += 1
    if visited > page_count {
      return Err(failure.DbError.Corrupt(page: page_number, message: "table page graph contains a cycle"))
    }
    let image = read_page(path, page_number, page_size)?
    let decoded = page.decode(image, page_number, usable_size)?
    match decoded.kind {
      page.LeafTable => {
        leaf_pages += [page_number]
        for cell in decoded.cells {
          match cell {
            page.TableLeaf(table_cell) => {
              let full = assemble_payload(path, page_number, page_size, usable_size, table_cell.local_payload, table_cell.payload_size, table_cell.overflow_page, page_count)?
              let values = record.decode(full)?
              rows += [Row(rowid: table_cell.rowid, values: values)]
            }
            else => { return Err(failure.DbError.Corrupt(page: page_number, message: "non-table-leaf cell on a leaf table page")) }
          }
        }
      }
      page.InteriorTable => {
        for cell in decoded.cells {
          match cell {
            page.TableInterior(interior_cell) => { stack += [interior_cell.left_child] }
            else => { return Err(failure.DbError.Corrupt(page: page_number, message: "non-table-interior cell on an interior table page")) }
          }
        }
        let right = decoded.right_child ?? 0
        if right <= 0 {
          return Err(failure.DbError.Corrupt(page: page_number, message: "interior table page has no right child"))
        }
        stack += [right]
      }
      else => { return Err(failure.DbError.Corrupt(page: page_number, message: "unexpected page kind in table tree")) }
    }
  }
  let ordered = rows |> sort-by .rowid
  Ok(TableScan(rows: ordered, leaf_pages: leaf_pages))
}

proc scan_index(path: Path, root: Int, page_size: Int, usable_size: Int, page_count: Int, keys: List[ordering.KeyPart]) -> Result[List[List[value.Value]], failure.DbError] {
  var records: List[List[value.Value]] = []
  var stack: List[Int] = [root]
  var visited = 0
  while stack.len() > 0 {
    let page_number = stack[stack.len() - 1]
    stack = stack[..stack.len() - 1]
    if page_number <= 0 or page_number > page_count {
      return Err(failure.DbError.Corrupt(page: page_number, message: "index child page is outside the database"))
    }
    visited += 1
    if visited > page_count {
      return Err(failure.DbError.Corrupt(page: page_number, message: "index page graph contains a cycle"))
    }
    let image = read_page(path, page_number, page_size)?
    let decoded = page.decode(image, page_number, usable_size)?
    match decoded.kind {
      page.LeafIndex => {
        var previous: List[value.Value] = []
        var has_previous = false
        for cell in decoded.cells {
          match cell {
            page.IndexLeaf(index_cell) => {
              let full = assemble_payload(path, page_number, page_size, usable_size, index_cell.local_payload, index_cell.payload_size, index_cell.overflow_page, page_count)?
              let values = record.decode(full)?
              if has_previous {
                let order = ordering.compare_index(previous, values, keys, 1)?
                if order > 0 {
                  return Err(failure.DbError.Corrupt(page: page_number, message: "index leaf cells are not sorted"))
                }
              }
              previous = values
              has_previous = true
              records += [values]
            }
            else => { return Err(failure.DbError.Corrupt(page: page_number, message: "non-index-leaf cell on a leaf index page")) }
          }
        }
      }
      page.InteriorIndex => {
        for cell in decoded.cells {
          match cell {
            page.IndexInterior(interior_cell) => {
              let full = assemble_payload(path, page_number, page_size, usable_size, interior_cell.local_payload, interior_cell.payload_size, interior_cell.overflow_page, page_count)?
              let _ = record.decode(full)?
              stack += [interior_cell.left_child]
            }
            else => { return Err(failure.DbError.Corrupt(page: page_number, message: "non-index-interior cell on an interior index page")) }
          }
        }
        let right = decoded.right_child ?? 0
        if right <= 0 {
          return Err(failure.DbError.Corrupt(page: page_number, message: "interior index page has no right child"))
        }
        stack += [right]
      }
      else => { return Err(failure.DbError.Corrupt(page: page_number, message: "unexpected page kind in index tree")) }
    }
  }
  Ok(records)
}

pure same_value(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right {
      value.SqlNull => true
      else => false
    }
    value.SqlInt(a) => match right {
      value.SqlInt(b) => a == b
      else => false
    }
    value.SqlReal(a) => match right {
      value.SqlReal(b) => real_bits_equal(a, b)
      else => false
    }
    value.SqlText(a) => match right {
      value.SqlText(b) => a == b
      else => false
    }
    value.SqlBlob(a) => match right {
      value.SqlBlob(b) => a == b
      else => false
    }
  }
}

pure affinity_equal(expected: value.Value, stored: value.Value) -> Bool {
  match expected {
    value.SqlReal(number) => match stored {
      value.SqlReal(actual) => real_bits_equal(number, actual)
      value.SqlInt(integer) => real_equals_int(number, integer)
      else => false
    }
    else => same_value(expected, stored)
  }
}

pure real_equals_int(real: Float, integer: Int) -> Bool {
  match real.floor() {
    Ok(floored) => floored == integer and real == floored.float()
    Err(_) => false
  }
}

pure real_bits_equal(left: Float, right: Float) -> Bool {
  match bytes.pack_float(left, "binary64", "big") {
    Ok(a) => match bytes.pack_float(right, "binary64", "big") {
      Ok(b) => a == b
      Err(_) => false
    }
    Err(_) => false
  }
}

pure index_key_value(row: Row, index_name: Str) -> value.Value {
  if index_name == "idx_label" {
    row.values[0]
  } else if index_name == "idx_i" {
    row.values[1]
  } else {
    row.values[2]
  }
}

proc main() {
let base = p".work/tmp"
base.mkdir()?
let root = fs.tempdir_in(base)?
let dir = root.host_path()?

for page_size in [512, 1024, 4096, 65536] {
  let dbpath = dir / f"interop_{page_size}.db"
  let big_len = page_size * 2 + 37
  let big_text = "o".repeat(big_len)?
  let big_blob = bytes.zero(big_len)?
  let min_int = -9223372036854775807 - 1
  var expected_rows: List[Row] = []
  var masters: List[MasterEntry] = []
  {
    let db = sqlite.open(dbpath)?
    defer { db.close() }
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE items(label TEXT, i INTEGER, r REAL, t TEXT, b BLOB)")?
    let _ = db.execute("INSERT INTO items(rowid,label,i,r,t,b) VALUES (?,?,?,?,?,?)", params: [-1, "nulls", null, null, null, null])?
    let _ = db.execute("INSERT INTO items(rowid,label,i,r,t,b) VALUES (?,?,?,?,?,?)", params: [min_int, "extreme-min", min_int, -3.5, "min", bytes.from_ints([0, 255, 1])?])?
    let _ = db.execute("INSERT INTO items(rowid,label,i,r,t,b) VALUES (?,?,?,?,?,?)", params: [9223372036854775807, "extreme-max", 9223372036854775807, 1.5, "héllo", bytes.from_ints([0, 255, 2, 3])?])?
    let _ = db.execute("INSERT INTO items(rowid,label,i,r,t,b) VALUES (?,?,?,?,?,?)", params: [7, "empty", 0, 0.0, "", bytes.from_text("")])?
    let _ = db.execute("INSERT INTO items(rowid,label,i,r,t,b) VALUES (?,?,?,?,?,?)", params: [8, "negative", -1, -2.25, "mixed", bytes.from_ints([7, 8, 9])?])?
    let _ = db.execute("INSERT INTO items(rowid,label,i,r,t,b) VALUES (?,?,?,?,?,?)", params: [9, "overflow", 42, 3.25, big_text, big_blob])?
    let _ = db.execute("INSERT INTO items(rowid,label,i,r,t,b) VALUES (?,?,?,?,?,?)", params: [10, "wide-int", 9007199254740993, 2.5, "a", bytes.from_ints([0])?])?
    let _ = db.execute("INSERT INTO items(rowid,label,i,r,t,b) VALUES (?,?,?,?,?,?)", params: [11, "one", 1, 1.0, "A", bytes.from_ints([255])?])?
    let _ = db.execute("INSERT INTO items(rowid,label,i,r,t,b) VALUES (?,?,?,?,?,?)", params: [12, "lower", -32768, -0.5, "b", bytes.from_ints([16, 32])?])?
    let _ = db.execute("CREATE INDEX idx_label ON items(label)")?
    let _ = db.execute("CREATE UNIQUE INDEX idx_i ON items(i)")?
    let _ = db.execute("CREATE INDEX idx_desc ON items(r DESC)")?
    let _ = db.execute("VACUUM")?
    let _ = db.execute("CREATE TABLE waste(x BLOB)")?
    let waste_blob = bytes.zero(page_size)?
    for i in range(12) {
      let _ = db.execute("INSERT INTO waste(x) VALUES (?)", params: [waste_blob])?
    }
    let _ = db.execute("DROP TABLE waste")?
    let row_result = db.query("SELECT rowid, label, i, r, t, b FROM items ORDER BY rowid")?
    for row in row_result.rows {
      let rowid_any: Any = row[0]
      if rowid_any is Int {
        var values: List[value.Value] = []
        for j in range(1, 6) {
          values += [sql_cell_value(row[j])]
        }
        expected_rows += [Row(rowid: rowid_any, values: values)]
      } else {
        assert false, "rowid column is not an integer"
      }
    }
    let master_result = db.query("SELECT name, type, rootpage FROM sqlite_master ORDER BY name")?
    for row in master_result.rows {
      let name_any: Any = row[0]
      let type_any: Any = row[1]
      let root_any: Any = row[2]
      if name_any is Str {
        if type_any is Str {
          if root_any is Int {
            masters += [MasterEntry(name: name_any, kind: type_any, root: root_any)]
          } else {
            assert false, "master rootpage is not an integer"
          }
        } else {
          assert false, "master type is not text"
        }
      } else {
        assert false, "master name is not text"
      }
    }
  }
  let header_image = bytes.read_at(dbpath, offset: 0, length: 100, regular: true)?
  let db_header = header.decode(header_image)?
  assert db_header.page_size == page_size, f"header page size for {page_size}"
  assert db_header.usable_size == page_size - db_header.reserved_bytes, f"usable size for {page_size}"
  assert db_header.schema_format == 4, f"schema format 4 for {page_size}"
  assert db_header.text_encoding == 1, f"UTF-8 encoding for {page_size}"
  assert db_header.largest_root_page == 0 and db_header.incremental_vacuum == 0, f"no auto-vacuum for {page_size}"
  assert db_header.page_count > 0, f"page count for {page_size}"
  assert db_header.freelist_trunk > 0 and db_header.freelist_pages > 0, f"freelist pages exist for {page_size}"
  let page_count = db_header.page_count
  let page_one = read_page(dbpath, 1, page_size)?
  let master_page = page.decode(page_one, 1, db_header.usable_size)?
  let master_kind = match master_page.kind {
    page.LeafTable => true
    else => false
  }
  assert master_kind, f"page 1 is a leaf table page for {page_size}"
  var master_rows: List[List[value.Value]] = []
  for cell in master_page.cells {
    match cell {
      page.TableLeaf(table_cell) => {
        let full = assemble_payload(dbpath, 1, page_size, db_header.usable_size, table_cell.local_payload, table_cell.payload_size, table_cell.overflow_page, page_count)?
        master_rows += [record.decode(full)?]
      }
      else => { assert false, f"unexpected master cell kind for {page_size}" }
    }
  }
  assert master_rows.len() == masters.len(), f"master row count for {page_size}"
  for entry in masters {
    var matches = 0
    for values in master_rows {
      if values.len() == 5 {
        let type_ok = same_value(value.SqlText(bytes.from_text(entry.kind)), values[0])
        let name_ok = same_value(value.SqlText(bytes.from_text(entry.name)), values[1])
        let root_ok = same_value(value.SqlInt(entry.root), values[3])
        if type_ok and name_ok and root_ok {
          matches += 1
        }
      }
    }
    assert matches == 1, f"master row typed values for {entry.name} at {page_size}"
  }
  var table_root = 0
  var specs: List[IndexSpec] = []
  for entry in masters {
    if entry.kind == "table" and entry.name == "items" {
      table_root = entry.root
    } else if entry.kind == "index" and entry.name == "idx_label" {
      specs += [IndexSpec(name: entry.name, root: entry.root, keys: [ordering.KeyPart(collation: value.Binary, descending: false)])]
    } else if entry.kind == "index" and entry.name == "idx_i" {
      specs += [IndexSpec(name: entry.name, root: entry.root, keys: [ordering.KeyPart(collation: value.Binary, descending: false)])]
    } else if entry.kind == "index" and entry.name == "idx_desc" {
      specs += [IndexSpec(name: entry.name, root: entry.root, keys: [ordering.KeyPart(collation: value.Binary, descending: true)])]
    }
  }
  assert table_root > 0, f"items table root for {page_size}"
  assert specs.len() == 3, f"three indexes for {page_size}"
  let scan = scan_table(dbpath, table_root, page_size, db_header.usable_size, page_count)?
  assert scan.rows.len() == expected_rows.len(), f"table row count for {page_size}"
  for i in range(scan.rows.len()) {
    let expected = expected_rows[i]
    let actual = scan.rows[i]
    assert actual.rowid == expected.rowid, f"rowid mismatch for {page_size}"
    assert actual.values.len() == expected.values.len(), f"column count for {page_size}"
    for j in range(expected.values.len()) {
      assert affinity_equal(expected.values[j], actual.values[j]), f"typed value mismatch at page_size {page_size} row {expected.rowid} column {j}"
    }
  }
  for spec in specs {
    let records = scan_index(dbpath, spec.root, page_size, db_header.usable_size, page_count, spec.keys)?
    assert records.len() == expected_rows.len(), f"index entry count for {spec.name} at {page_size}"
    for entry in records {
      assert entry.len() == 2, f"index record has key and rowid for {spec.name} at {page_size}"
      let rowid_value = entry[1]
      let rowid_ok = match rowid_value {
        value.SqlInt(_) => true
        else => false
      }
      assert rowid_ok, f"index trailing value is an integer rowid for {spec.name} at {page_size}"
    }
    for expected in expected_rows {
      var count = 0
      for entry in records {
        let maybe_rowid = match entry[1] {
          value.SqlInt(number) => number
          else => 0
        }
        if maybe_rowid == expected.rowid {
          assert affinity_equal(index_key_value(expected, spec.name), entry[0]), f"index key mismatch for {spec.name} row {expected.rowid} at {page_size}"
          count += 1
        }
      }
      assert count == 1, f"one index entry per row for {spec.name} row {expected.rowid} at {page_size}"
    }
  }
  var trunk_page = db_header.freelist_trunk
  var trunks = 0
  var leaves = 0
  var trunk_steps = 0
  while trunk_page != 0 {
    trunk_steps += 1
    assert trunk_steps <= page_count, f"freelist trunk chain too long for {page_size}"
    let image = read_page(dbpath, trunk_page, page_size)?
    let trunk = page.decode_freelist_trunk(image, trunk_page, db_header.usable_size)?
    trunks += 1
    leaves += trunk.leaves.len()
    for leaf in trunk.leaves {
      assert leaf > 0 and leaf <= page_count, f"freelist leaf in range for {page_size}"
    }
    trunk_page = trunk.next_trunk
  }
  assert trunks >= 1 and leaves >= 1, f"freelist trunks and leaves decoded for {page_size}"
  assert db_header.freelist_pages == trunks + leaves, f"freelist page count matches header for {page_size}"
  assert scan.leaf_pages.len() > 0, f"table leaf pages found for {page_size}"
  let leaf_number = scan.leaf_pages[0] ?? 1
  let leaf_image = read_page(dbpath, leaf_number, page_size)?
  let leaf_page = page.decode(leaf_image, leaf_number, db_header.usable_size)?
  let prefix = if leaf_number == 1 { leaf_image[..100] } else { null }
  let rebuilt = page.encode(page.PageContent(kind: leaf_page.kind, cells: leaf_page.cells, right_child: leaf_page.right_child), leaf_number, page_size, db_header.usable_size, prefix)?
  let copy_path = dir / f"copy_{page_size}.db"
  let whole = dbpath.read_bytes()?
  copy_path.write(whole)?
  let written = bytes.write_at(copy_path, offset: (leaf_number - 1) * page_size, data: rebuilt, regular: true)?
  assert written == page_size, f"rebuilt page write size for {page_size}"
  {
    let copy_db = sqlite.open(copy_path)?
    defer { copy_db.close() }
    let integrity = copy_db.query("PRAGMA integrity_check")?
    assert is_ok_cell(integrity.rows[0][0]), f"PRAGMA integrity_check is not ok for {page_size}"
  }
  print f"interop page_size={page_size} rows={scan.rows.len()} indexes={specs.len()} freelist={trunks}+{leaves} rebuilt_page={leaf_number} ok"
}
root.close()?
print "interop ok"
}
