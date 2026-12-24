use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.value
use src.storage.codec.header
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.tree.index
use src.storage.tree.source
use src.storage.tree.table
use src.storage.tree.types as tree

type SqlParam = Union[Int, Float, Str, Bytes, Bool]?
type ExpectedRow = {rowid: Int, values: List[value.Value]}
type SchemaRec = {kind: Str, name: Str, tbl_name: Str, root: Int, values: List[value.Value]}
type KeySpec = {name: Str, root: Int, keys: List[ordering.KeyPart], query: Str, kind: Str, pad_short: Bool}
type DbStats = {tables: Int, rows: Int, entries: Int, seeks: Int, disagreements: Int}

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

pure real_bits_equal(left: Float, right: Float) -> Bool {
  match bytes.pack_float(left, "binary64", "big") {
    Ok(a) => match bytes.pack_float(right, "binary64", "big") {
      Ok(b) => a == b
      Err(_) => false
    }
    Err(_) => false
  }
}

pure real_equals_int(real: Float, integer: Int) -> Bool {
  match real.floor() {
    Ok(floored) => floored == integer and real == floored.float(),
    Err(_) => false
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

pure expected_equal(expected: List[value.Value], actual: List[value.Value], pad_short: Bool) -> Bool {
  if actual.len() > expected.len() {
    return false
  }
  if !pad_short and actual.len() != expected.len() {
    return false
  }
  for i in range(expected.len()) {
    let stored = if i < actual.len() { actual[i] } else { value.SqlNull }
    if !affinity_equal(expected[i], stored) {
      return false
    }
  }
  true
}

pure value_text(item: value.Value) -> Str {
  match item {
    value.SqlText(text) => text.decode_lossy()
    else => ""
  }
}

pure value_int(item: value.Value) -> Int {
  match item {
    value.SqlInt(number) => number
    else => 0
  }
}

proc query_values(path: Path, sql: Str) -> Result[List[List[value.Value]]] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let result = db.query(sql)?
  var rows: List[List[value.Value]] = []
  for row in result.rows {
    var values: List[value.Value] = []
    for j in range(row.len()) {
      values += [sql_cell_value(row[j])]
    }
    rows += [values]
  }
  Ok(rows)
}

pure binary_part() -> ordering.KeyPart {
  ordering.KeyPart(collation: value.Binary, descending: false)
}

pure desc_part() -> ordering.KeyPart {
  ordering.KeyPart(collation: value.Binary, descending: true)
}

pure nocase_part() -> ordering.KeyPart {
  ordering.KeyPart(collation: value.NoCase, descending: false)
}

pure schema_key(kind: Str, name: Str) -> Str {
  f"{kind}:{name}"
}

pure schema_root(schema: Map[SchemaRec], kind: Str, name: Str) -> Int {
  match schema.get(schema_key(kind, name)) {
    Ok(rec) => rec.root
    Err(_) => 0
  }
}

pure build_schema(rows: List[List[value.Value]]) -> Map[SchemaRec] {
  var out: Map[SchemaRec] = {}
  for values in rows {
    if values.len() >= 4 {
      let kind = value_text(values[0])
      let name = value_text(values[1])
      let tbl_name = value_text(values[2])
      let root = value_int(values[3])
      let rec = SchemaRec(kind: kind, name: name, tbl_name: tbl_name, root: root, values: values)
      out[schema_key(kind, name)] = rec
    }
  }
  out
}

pure item_params(rowid: Int, page_size: Int, long_text_a: Str, long_text_b: Str, long_blob: Bytes, small_blobs: List[Bytes], r_choices: List[Float]) -> List[SqlParam] {
  let min_rowid = -9223372036854775807
  let max_rowid = 9223372036854775806
  let normal_max = 10 + 3 * 5200
  let special = rowid < 10 or rowid > normal_max or (rowid - 10) % 3 != 0
  let n = if special { 0 } else { (rowid - 10) / 3 }
  var label = f"label-{rowid}"
  var i_value = if rowid == 1000000 { 9007199254740993 } else { rowid }
  var r_value = r_choices[n % 8]
  var t_value = if n % 31 == 0 { "" } else { f"txt-{rowid}" }
  var b_value: SqlParam = if n % 41 == 0 { null } else if n % 43 == 0 { small_blobs[4] } else { small_blobs[n % 5] }
  if special {
    if rowid == min_rowid {
      label = "special-min"
      i_value = min_rowid
      r_value = -3.5
      t_value = "m"
      b_value = null
    } else if rowid == -1000000 {
      label = "special-neg"
      i_value = -1000000
      r_value = 1.25
      t_value = "n"
      b_value = small_blobs[4]
    } else if rowid == -7 {
      label = "empty"
      i_value = -7
      r_value = 0.0
      t_value = ""
      b_value = small_blobs[0]
    } else if rowid == -1 {
      label = "serveA"
      i_value = -1
      r_value = -2.25
      t_value = "Abc"
      b_value = null
    } else if rowid == 0 {
      label = "servea"
      i_value = 0
      r_value = 1.5
      t_value = "abc"
      b_value = small_blobs[1]
    } else if rowid == 1 {
      label = "text-long"
      i_value = 1
      r_value = 4.5
      t_value = long_text_a
      b_value = null
    } else if rowid == 2 {
      label = "text-long-two"
      i_value = 2
      r_value = 2.0
      t_value = long_text_b
      b_value = null
    } else if rowid == 7 {
      label = "blob-long"
      i_value = 7
      r_value = 0.5
      t_value = ""
      b_value = long_blob
    } else if rowid == 1000000 {
      label = "wide"
      i_value = 9007199254740993
      r_value = 2.5
      t_value = "héllo"
      b_value = small_blobs[2]
    } else if rowid == max_rowid {
      label = "special-max"
      i_value = max_rowid
      r_value = 1.0
      t_value = "Z"
      b_value = small_blobs[3]
    }
  }
  let params: List[SqlParam] = [rowid, label, i_value, r_value, t_value, b_value]
  params
}

proc build_database(path: Path, page_size: Int, item_count: Int, kv_count: Int, auto_vacuum: Bool) -> Result[Unit] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute(f"PRAGMA page_size={page_size}")?
  if auto_vacuum {
    let _ = db.execute("PRAGMA auto_vacuum=FULL")?
  }
  let _ = db.execute("CREATE TABLE items(label TEXT NOT NULL, i INTEGER NOT NULL, r REAL NOT NULL, t TEXT NOT NULL, b BLOB)")?
  let _ = db.execute("CREATE TABLE kv(v TEXT, k2 INTEGER NOT NULL, k1 TEXT NOT NULL, PRIMARY KEY(k1, k2)) WITHOUT ROWID")?
  let min_rowid = -9223372036854775807
  let max_rowid = 9223372036854775806
  let specials = [min_rowid, -1000000, -7, -1, 0, 1, 2, 7, 1000000, max_rowid]
  var rowids: List[Int] = []
  for rid in specials { rowids += [rid] }
  let normal_count = item_count - specials.len()
  for n in range(normal_count) {
    rowids += [10 + 3 * n]
  }
  let total = rowids.len()
  let long_text_a = "A".repeat(page_size * 3 + 17)?
  let long_text_b = "B".repeat(page_size * 2 + 31)?
  let long_blob = bytes.zero(page_size * 4 + 9)?
  let small_blobs: List[Bytes] = [
    bytes.from_ints([0, 255, 1])?,
    bytes.from_ints([7, 8, 9])?,
    bytes.from_ints([255])?,
    bytes.from_ints([0])?,
    bytes.from_text(""),
  ]
  let r_choices: List[Float] = [0.0, 1.5, -2.25, 3.0, -0.5, 1e100, -1e-100, 2.0]
  let _ = db.execute("BEGIN")?
  let batch_size = 50
  var item_batch: List[SqlParam] = []
  var item_in_batch = 0
  for k in range(total) {
    let index = if k % 2 == 0 { total - 1 - k / 2 } else { k / 2 }
    let row_params = item_params(rowids[index], page_size, long_text_a, long_text_b, long_blob, small_blobs, r_choices)
    for p in row_params {
      item_batch += [p]
    }
    item_in_batch += 1
    if item_in_batch == batch_size or k == total - 1 {
      var clauses: List[Str] = []
      for _ in range(item_in_batch) {
        clauses += ["(?,?,?,?,?,?)"]
      }
      let sql = "INSERT INTO items(rowid,label,i,r,t,b) VALUES " + clauses.join(",")
      let _ = db.execute(sql, params: item_batch)?
      item_batch = []
      item_in_batch = 0
    }
  }
  var kv_batch: List[SqlParam] = []
  var kv_in_batch = 0
  for k in range(kv_count) {
    let idx = if k % 2 == 0 { kv_count - 1 - k / 2 } else { k / 2 }
    let k1 = f"g{idx % 37}"
    let k2 = if idx == 0 { min_rowid } else if idx == 1 { max_rowid } else { idx - kv_count / 2 }
    var v_value: SqlParam = f"v-{idx}"
    if idx == 1 {
      v_value = long_text_b
    } else if idx % 53 == 0 {
      v_value = null
    } else if idx % 37 == 0 {
      v_value = ""
    }
    let kv_params: List[SqlParam] = [k1, k2, v_value]
    for p in kv_params {
      kv_batch += [p]
    }
    kv_in_batch += 1
    if kv_in_batch == batch_size or k == kv_count - 1 {
      var clauses: List[Str] = []
      for _ in range(kv_in_batch) {
        clauses += ["(?,?,?)"]
      }
      let sql = "INSERT INTO kv(k1,k2,v) VALUES " + clauses.join(",")
      let _ = db.execute(sql, params: kv_batch)?
      kv_batch = []
      kv_in_batch = 0
    }
  }
  let _ = db.execute("COMMIT")?
  let _ = db.execute("CREATE INDEX idx_label ON items(label)")?
  let _ = db.execute("CREATE UNIQUE INDEX idx_i ON items(i)")?
  let _ = db.execute("CREATE INDEX idx_multi ON items(label, i)")?
  let _ = db.execute("CREATE INDEX idx_desc ON items(r DESC)")?
  let _ = db.execute("CREATE INDEX idx_nocase ON items(label COLLATE NOCASE)")?
  let _ = db.execute("DELETE FROM items WHERE rowid > 200 AND rowid < 260")?
  let _ = db.execute("DELETE FROM items WHERE rowid > 200 AND rowid < 20000 AND rowid % 97 = 7")?
  let _ = db.execute("DELETE FROM kv WHERE k2 < 0 AND k2 > -1000")?
  Ok(())
}

proc collect_table_rows(snapshot: cpage.Snapshot, root: Int, direction: tree.Direction, max_payload: Int) -> Result[List[table.TableRow]] {
  var rows: List[table.TableRow] = []
  for row in table.scan(snapshot, root, direction, null, max_payload) {
    rows += [row]
  }
  Ok(rows)
}

proc collect_index_records(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], direction: tree.Direction, max_payload: Int) -> Result[List[index.KeyRecord]] {
  var records: List[index.KeyRecord] = []
  for entry in index.scan(snapshot, root, keys, direction, max_payload) {
    records += [entry]
  }
  Ok(records)
}

proc compare_table_list(expected: List[ExpectedRow], native: List[table.TableRow], reverse: Bool) -> Result[Int] {
  var mismatches = 0
  if native.len() != expected.len() {
    mismatches += 1
  }
  let count = if native.len() < expected.len() { native.len() } else { expected.len() }
  for i in range(count) {
    let exp = if reverse { expected[expected.len() - 1 - i] } else { expected[i] }
    let act = native[i]
    var ok = act.rowid == exp.rowid
    match record.decode(act.record) {
      Ok(vals) => {
        if !expected_equal(exp.values, vals, true) {
          ok = false
        }
      }
      Err(_) => { ok = false }
    }
    if !ok {
      mismatches += 1
    }
  }
  Ok(mismatches)
}

pure compare_index_list(expected: List[List[value.Value]], native: List[index.KeyRecord], pad_short: Bool, reverse: Bool) -> Int {
  var mismatches = 0
  if native.len() != expected.len() {
    mismatches += 1
  }
  let count = if native.len() < expected.len() { native.len() } else { expected.len() }
  for i in range(count) {
    let exp = if reverse { expected[expected.len() - 1 - i] } else { expected[i] }
    if !expected_equal(exp, native[i].values, pad_short) {
      mismatches += 1
    }
  }
  mismatches
}

pure expected_row_index(rows: List[ExpectedRow], rowid: Int) -> Int {
  var lo = 0
  var hi = rows.len()
  while lo < hi {
    let mid = (lo + hi) / 2
    if rows[mid].rowid < rowid {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  if lo < rows.len() and rows[lo].rowid == rowid {
    lo
  } else {
    -1
  }
}

pure prefix_compare(record: List[value.Value], target: List[value.Value], keys: List[ordering.KeyPart]) -> Int {
  match ordering.compare_index(record, target, keys, target.len()) {
    Ok(order) => order
    Err(_) => 0
  }
}

pure expected_index_position(records: List[List[value.Value]], keys: List[ordering.KeyPart], target: List[value.Value]) -> Int {
  var lo = 0
  var hi = records.len()
  while lo < hi {
    let mid = (lo + hi) / 2
    if prefix_compare(records[mid], target, keys) < 0 {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  if lo < records.len() {
    lo
  } else {
    -1
  }
}

proc table_probes(rows: List[ExpectedRow], count: Int) -> List[Int] {
  var probes: List[Int] = [-9223372036854775807 - 1, 9223372036854775807]
  let total = rows.len()
  if total == 0 {
    return probes
  }
  var k = 0
  while probes.len() < count {
    let pick = (k * 7919 + 17) % total
    let base = rows[pick].rowid
    var probe = base
    if k % 2 == 1 {
      probe = if base < 9223372036854775807 { base + 1 } else { base - 1 }
    }
    probes += [probe]
    k += 1
  }
  probes
}

pure high_blob() -> Bytes {
  bytes.from_ints([255, 255, 255]) ?? bytes.from_text("")
}

proc index_probes(expected: List[List[value.Value]], keys: List[ordering.KeyPart], kind: Str, count: Int) -> List[List[value.Value]] {
  var probes: List[List[value.Value]] = [
    [value.SqlNull],
    [value.SqlBlob(high_blob())],
  ]
  if expected.len() == 0 {
    return probes
  }
  var k = 0
  while probes.len() < count {
    if k % 2 == 0 {
      let pick = (k * 6151 + 29) % expected.len()
      let rec = expected[pick]
      let prefix_len = if k % 4 == 0 { 1 } else { keys.len() }
      var target: List[value.Value] = []
      let take = if prefix_len < rec.len() { prefix_len } else { rec.len() }
      for i in range(take) {
        target += [rec[i]]
      }
      probes += [target]
    } else if kind == "int" {
      probes += [[value.SqlInt(20000 + (k % 40000))]]
    } else if kind == "real" {
      let miss = (k % 100).float() * 0.5 + 0.125
      probes += [[value.SqlReal(miss)]]
    } else if kind == "kv" {
      probes += [[value.SqlText(bytes.from_text(f"zzz-probe-{k}"))]]
    } else {
      probes += [[value.SqlText(bytes.from_text(f"probe-{k}"))]]
    }
    k += 1
  }
  probes
}

proc verify_database(label: Str, path: Path, page_size: Int, item_count: Int, kv_count: Int, auto_vacuum: Bool) -> Result[DbStats] {
  build_database(path, page_size, item_count, kv_count, auto_vacuum)?
  let max_payload = page_size * 8 + 1000
  let snapshot = source.open_quiescent(path)?
  var disagreements = 0
  var rows_compared = 0
  var entries_compared = 0
  var seeks_compared = 0
  var tables_compared = 0
  if auto_vacuum {
    let head = header.decode(bytes.read_at(path, offset: 0, length: 100, regular: true)?)?
    if head.largest_root_page <= 0 {
      disagreements += 1
    }
    print f"{label}: auto_vacuum largest_root_page={head.largest_root_page} pages={head.page_count}"
  }
  var native_schema_values: List[List[value.Value]] = []
  let schema_native_rows = collect_table_rows(snapshot, 1, tree.Forward, max_payload)?
  for row in schema_native_rows {
    native_schema_values += [record.decode(row.record)?]
  }
  let native_schema = build_schema(native_schema_values)
  let oracle_schema_rows = query_values(path, "SELECT type, name, tbl_name, rootpage FROM sqlite_master ORDER BY type, name")?
  var matched_schema = 0
  for orow in oracle_schema_rows {
    let kind = value_text(orow[0])
    let name = value_text(orow[1])
    match native_schema.get(schema_key(kind, name)) {
      Ok(rec) => {
        matched_schema += 1
        var ok = true
        if rec.values.len() < 4 {
          ok = false
        } else {
          for j in range(4) {
            if !same_value(orow[j], rec.values[j]) {
              ok = false
            }
          }
        }
        if !ok {
          disagreements += 1
        }
      }
      Err(_) => { disagreements += 1 }
    }
  }
  if matched_schema != oracle_schema_rows.len() or native_schema.len() != oracle_schema_rows.len() {
    disagreements += 1
  }
  print f"{label}: schema trees={native_schema.len()} matched={matched_schema}"

  let items_root = schema_root(native_schema, "table", "items")
  var expected_rows: List[ExpectedRow] = []
  let oracle_item_rows = query_values(path, "SELECT rowid, label, i, r, t, b FROM items ORDER BY rowid")?
  for orow in oracle_item_rows {
    let rid = value_int(orow[0])
    var vals: List[value.Value] = []
    for j in range(1, orow.len()) {
      vals += [orow[j]]
    }
    expected_rows += [ExpectedRow(rowid: rid, values: vals)]
  }
  if item_count >= 5000 and expected_rows.len() < 5000 {
    disagreements += 1
  }
  if items_root <= 0 {
    disagreements += 1
  } else {
    let forward_rows = collect_table_rows(snapshot, items_root, tree.Forward, max_payload)?
    disagreements += compare_table_list(expected_rows, forward_rows, false)?
    tables_compared += 1
    rows_compared += expected_rows.len()
    let backward_rows = collect_table_rows(snapshot, items_root, tree.Backward, max_payload)?
    disagreements += compare_table_list(expected_rows, backward_rows, true)?
    tables_compared += 1
    rows_compared += expected_rows.len()
    let probes = table_probes(expected_rows, 500)
    for probe in probes {
      let pos = expected_row_index(expected_rows, probe)
      let found = table.seek(snapshot, items_root, probe, max_payload)?
      if pos < 0 {
        if found != null {
          disagreements += 1
        }
      } else if found == null {
        disagreements += 1
      } else {
        let exp = expected_rows[pos]
        let row = found ?? table.TableRow(rowid: 0, record: bytes.from_text(""))
        var ok = row.rowid == exp.rowid
        match record.decode(row.record) {
          Ok(vals) => {
            if !expected_equal(exp.values, vals, true) {
              ok = false
            }
          }
          Err(_) => { ok = false }
        }
        if !ok {
          disagreements += 1
        }
      }
      seeks_compared += 1
    }
  }

  let specs: List[KeySpec] = [
    KeySpec(name: "idx_label", root: schema_root(native_schema, "index", "idx_label"), keys: [binary_part(), binary_part()], query: "SELECT label, rowid FROM items ORDER BY label COLLATE BINARY, rowid", kind: "label", pad_short: false),
    KeySpec(name: "idx_i", root: schema_root(native_schema, "index", "idx_i"), keys: [binary_part(), binary_part()], query: "SELECT i, rowid FROM items ORDER BY i, rowid", kind: "int", pad_short: false),
    KeySpec(name: "idx_multi", root: schema_root(native_schema, "index", "idx_multi"), keys: [binary_part(), binary_part(), binary_part()], query: "SELECT label, i, rowid FROM items ORDER BY label, i, rowid", kind: "multi", pad_short: false),
    KeySpec(name: "idx_desc", root: schema_root(native_schema, "index", "idx_desc"), keys: [desc_part(), binary_part()], query: "SELECT r, rowid FROM items ORDER BY r DESC, rowid", kind: "real", pad_short: false),
    KeySpec(name: "idx_nocase", root: schema_root(native_schema, "index", "idx_nocase"), keys: [nocase_part(), binary_part()], query: "SELECT label, rowid FROM items ORDER BY label COLLATE NOCASE, rowid", kind: "label", pad_short: false),
    KeySpec(name: "kv", root: schema_root(native_schema, "table", "kv"), keys: [binary_part(), binary_part()], query: "SELECT k1, k2, v FROM kv ORDER BY k1 COLLATE BINARY, k2", kind: "kv", pad_short: true),
  ]
  for spec in specs {
    if spec.root <= 0 {
      disagreements += 1
    } else {
      let expected = query_values(path, spec.query)?
      let forward = collect_index_records(snapshot, spec.root, spec.keys, tree.Forward, max_payload)?
      disagreements += compare_index_list(expected, forward, spec.pad_short, false)
      let backward = collect_index_records(snapshot, spec.root, spec.keys, tree.Backward, max_payload)?
      disagreements += compare_index_list(expected, backward, spec.pad_short, true)
      entries_compared += expected.len() * 2
      let probes = index_probes(expected, spec.keys, spec.kind, if page_size == 65536 { 60 } else { 500 })
      for target in probes {
        let pos = expected_index_position(expected, spec.keys, target)
        let found = index.seek(snapshot, spec.root, spec.keys, target, max_payload)?
        if pos < 0 {
          if found != null {
            disagreements += 1
          }
        } else if found == null {
          disagreements += 1
        } else {
          let entry = found ?? index.KeyRecord(values: [])
          if !expected_equal(expected[pos], entry.values, spec.pad_short) {
            disagreements += 1
          }
        }
        seeks_compared += 1
      }
    }
  }
  print f"{label}: page_size={page_size} rows={expected_rows.len()} schema={native_schema.len()} scans_entries={entries_compared} seeks={seeks_compared} disagreements={disagreements}"
  Ok(DbStats(tables: tables_compared, rows: rows_compared, entries: entries_compared, seeks: seeks_compared, disagreements: disagreements))
}

type CorruptTree = {name: Str, root: Int, keys: List[ordering.KeyPart], is_table: Bool}

proc table_count(snapshot: cpage.Snapshot, root: Int, max_payload: Int) -> Result[Int] {
  var count = 0
  for _ in table.scan(snapshot, root, tree.Forward, null, max_payload) {
    count += 1
  }
  Ok(count)
}

proc index_count(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], max_payload: Int) -> Result[Int] {
  var count = 0
  for _ in index.scan(snapshot, root, keys, tree.Forward, max_payload) {
    count += 1
  }
  Ok(count)
}

pure classify_outcome(result: Result[Int]) -> Str {
  match result {
    Ok(_) => "rows"
    Err(failure.DbError.Sql {..}) => "typed"
    Err(failure.DbError.Unsupported {..}) => "typed"
    Err(failure.DbError.Constraint {..}) => "typed"
    Err(failure.DbError.Mismatch {..}) => "typed"
    Err(failure.DbError.TooBig {..}) => "typed"
    Err(failure.DbError.Range {..}) => "typed"
    Err(failure.DbError.Misuse {..}) => "typed"
    Err(failure.DbError.Busy {..}) => "typed"
    Err(failure.DbError.BusyRecovery {..}) => "typed"
    Err(failure.DbError.BusySnapshot {..}) => "typed"
    Err(failure.DbError.Locked {..}) => "typed"
    Err(failure.DbError.ReadOnly {..}) => "typed"
    Err(failure.DbError.Interrupted {..}) => "typed"
    Err(failure.DbError.SchemaChanged {..}) => "typed"
    Err(failure.DbError.CantOpen {..}) => "typed"
    Err(failure.DbError.NotADatabase {..}) => "typed"
    Err(failure.DbError.Corrupt {..}) => "typed"
    Err(failure.DbError.Full {..}) => "typed"
    Err(failure.DbError.Io {..}) => "typed"
    Err(failure.DbError.ResourceLimit {..}) => "typed"
    Err(_) => "bad"
  }
}

proc corrupt_fuzz(auto_path: Path, corrupt_path: Path, page_size: Int) -> Result[List[Int]] {
  let clean_snap = source.open_quiescent(auto_path)?
  let max_payload = page_size * 8 + 1000
  let schema_rows = collect_table_rows(clean_snap, 1, tree.Forward, max_payload)?
  var schema_values: List[List[value.Value]] = []
  for row in schema_rows {
    schema_values += [record.decode(row.record)?]
  }
  let schema = build_schema(schema_values)
  let trees: List[CorruptTree] = [
    CorruptTree(name: "items", root: schema_root(schema, "table", "items"), keys: [], is_table: true),
    CorruptTree(name: "idx_label", root: schema_root(schema, "index", "idx_label"), keys: [binary_part(), binary_part()], is_table: false),
    CorruptTree(name: "idx_i", root: schema_root(schema, "index", "idx_i"), keys: [binary_part(), binary_part()], is_table: false),
    CorruptTree(name: "idx_multi", root: schema_root(schema, "index", "idx_multi"), keys: [binary_part(), binary_part(), binary_part()], is_table: false),
    CorruptTree(name: "idx_desc", root: schema_root(schema, "index", "idx_desc"), keys: [desc_part(), binary_part()], is_table: false),
    CorruptTree(name: "idx_nocase", root: schema_root(schema, "index", "idx_nocase"), keys: [nocase_part(), binary_part()], is_table: false),
    CorruptTree(name: "kv", root: schema_root(schema, "table", "kv"), keys: [binary_part(), binary_part()], is_table: false),
  ]
  let base_bytes = auto_path.read_bytes()?
  corrupt_path.write(base_bytes)?
  let file_size = base_bytes.len()
  let min_offset = page_size
  let span = file_size - min_offset
  var state = 20261224
  var row_outcomes = 0
  var typed_failures = 0
  var bad_outcomes = 0
  for iteration in range(300) {
    state = (state * 1103515245 + 12345) % 2147483648
    let offset = min_offset + (state % span)
    let old = base_bytes.byte_at(offset) ?? 0
    state = (state * 1103515245 + 12345) % 2147483648
    let replacement = (old + 1 + (state % 254)) % 256
    let new_byte = bytes.from_ints([replacement]) ?? bytes.from_text("")
    let old_byte = bytes.from_ints([old]) ?? bytes.from_text("")
    let _ = bytes.write_at(corrupt_path, offset: offset, data: new_byte, regular: true)?
    match source.open_quiescent(corrupt_path) {
      Ok(snapshot) => {
        for spec in trees {
          let outcome = if spec.is_table {
            classify_outcome(table_count(snapshot, spec.root, max_payload))
          } else {
            classify_outcome(index_count(snapshot, spec.root, spec.keys, max_payload))
          }
          if outcome == "rows" {
            row_outcomes += 1
          } else if outcome == "typed" {
            typed_failures += 1
          } else {
            bad_outcomes += 1
          }
        }
      }
      Err(error) => {
        let outcome = match error {
          failure.DbError.Corrupt {..} => "typed"
          failure.DbError.NotADatabase {..} => "typed"
          failure.DbError.Unsupported {..} => "typed"
          failure.DbError.Io {..} => "typed"
          else => "bad"
        }
        if outcome == "typed" {
          typed_failures += 1
        } else {
          bad_outcomes += 1
        }
      }
    }
    let _ = bytes.write_at(corrupt_path, offset: offset, data: old_byte, regular: true)?
  }
  print f"corrupt: mutations=300 trees={trees.len()} rows_outcomes={row_outcomes} typed_failures={typed_failures} bad={bad_outcomes}"
  Ok([row_outcomes, typed_failures, bad_outcomes])
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  var tables = 0
  var rows = 0
  var entries = 0
  var seeks = 0
  var disagreements = 0
  for page_size in [512, 4096, 65536] {
    let label = f"main_{page_size}"
    let path = dir / f"main_{page_size}.db"
    let stats = verify_database(label, path, page_size, 5110, 1500, false)?
    tables += stats.tables
    rows += stats.rows
    entries += stats.entries
    seeks += stats.seeks
    disagreements += stats.disagreements
  }
  let auto_path = dir / "auto_512.db"
  let auto_stats = verify_database("auto_vacuum_512", auto_path, 512, 120, 80, true)?
  tables += auto_stats.tables
  rows += auto_stats.rows
  entries += auto_stats.entries
  seeks += auto_stats.seeks
  disagreements += auto_stats.disagreements
  print "reserved-bytes file: sqlite module cannot create reserved bytes (no PRAGMA or file-control surface); hand-made reserved-header tests cover it"
  let corrupt_stats = corrupt_fuzz(auto_path, dir / "corrupt.db", 512)?
  disagreements += corrupt_stats[2]
  print f"reference counts tables={tables} rows={rows} entries={entries} seeks={seeks} corrupt_mutations=300 corrupt_rows={corrupt_stats[0]} corrupt_typed={corrupt_stats[1]} disagreements={disagreements}"
  assert disagreements == 0, f"reference found {disagreements} disagreements"
  print "reference ok"
}
