##! Reference comparison of the native catalog with SQLite on synthetic, altered, replay and generated schemas.

use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.catalog.catalog
use src.sql.parser
use src.storage.tree.source
use sqlite

type Stats = {tables: Int, columns: Int, indexes: Int, rows: Int, views: Int, triggers: Int, disagreements: Int}
type SqlCell = Union[Int, Float, Str, Bytes]?
type OptText = {present: Bool, text: Str}
type RowExpect = {rowid: Int?, values: List[value.Value]}

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_stats() -> Stats {
  Stats(tables: 0, columns: 0, indexes: 0, rows: 0, views: 0, triggers: 0, disagreements: 0)
}

pure add_stats(left: Stats, right: Stats) -> Stats {
  Stats(
    tables: left.tables + right.tables,
    columns: left.columns + right.columns,
    indexes: left.indexes + right.indexes,
    rows: left.rows + right.rows,
    views: left.views + right.views,
    triggers: left.triggers + right.triggers,
    disagreements: left.disagreements + right.disagreements,
  )
}

pure lower_ascii(text: Str) -> Str {
  let n = text.byte_len()
  var out: List[Int] = []
  for i in range(n) {
    let b = text.byte_at(i) ?? 0
    if b >= 65 and b <= 90 {
      out += [b + 32]
    } else {
      out += [b]
    }
  }
  match bytes.from_ints(out) {
    Ok(data) => data.decode_lossy(),
    Err(_) => text
  }
}

pure sql_str(text: Str) -> Str {
  "'" + text.replace("'", with: "''") + "'"
}

pure quote_ident(text: Str) -> Str {
  "\"" + text.replace("\"", with: "\"\"") + "\""
}

pure text_cell(cell: SqlCell) -> Str {
  let anycell: Any = cell
  if anycell is Str {
    anycell
  } else {
    ""
  }
}

pure int_cell(cell: SqlCell) -> Int {
  let anycell: Any = cell
  if anycell is Int {
    anycell
  } else {
    0
  }
}

pure opt_text_cell(cell: SqlCell) -> OptText {
  let anycell: Any = cell
  if anycell == null {
    OptText(present: false, text: "")
  } else if anycell is Str {
    OptText(present: true, text: anycell)
  } else if anycell is Bytes {
    OptText(present: true, text: anycell.decode_lossy())
  } else {
    OptText(present: false, text: "")
  }
}

pure sql_cell_value(cell: SqlCell) -> value.Value {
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

pure real_bits_equal(left: Float, right: Float) -> Bool {
  match bytes.pack_float(left, "binary64", "big") {
    Ok(a) => match bytes.pack_float(right, "binary64", "big") {
      Ok(b) => a == b,
      Err(_) => false
    },
    Err(_) => false
  }
}

pure same_value(expected: value.Value, actual: value.Value) -> Bool {
  match expected {
    value.SqlNull => match actual { value.SqlNull => true, else => false }
    value.SqlInt(a) => match actual { value.SqlInt(b) => a == b, else => false }
    value.SqlReal(a) => match actual { value.SqlReal(b) => real_bits_equal(a, b), else => false }
    value.SqlText(a) => match actual { value.SqlText(b) => a == b, else => false }
    value.SqlBlob(a) => match actual { value.SqlBlob(b) => a == b, else => false }
  }
}

pure dummy_index() -> schema.Index {
  schema.Index(name: "", table: "", root_page: 0, unique: false, automatic: false, keys: [], filter: null, sql: null)
}

pure dummy_table() -> schema.Table {
  schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
}

pure find_column_position(columns: List[schema.Column], name: Str) -> Int {
  let key = lower_ascii(name)
  var found = -1
  var i = 0
  while i < columns.len() and found < 0 {
    if lower_ascii(columns[i].definition.name) == key {
      found = i
    }
    i += 1
  }
  found
}

pure pk_positions(table: schema.Table) -> List[Int] {
  var positions: List[Int] = []
  for _ in range(table.columns.len()) {
    positions += [0]
  }
  for i in range(table.columns.len()) {
    if table.columns[i].definition.primary_key {
      positions[i] = 1
    }
  }
  for constraint in table.body.keys {
    if constraint.primary {
      var order = 1
      for part in constraint.columns {
        match part.expr {
          ast.Column(reference) => {
            let pos = find_column_position(table.columns, reference.name)
            if pos >= 0 {
              positions[pos] = order
            }
          },
          else => {}
        }
        order += 1
      }
    }
  }
  positions
}

pure effective_notnull(table: schema.Table, column_index: Int, col: schema.Column, positions: List[Int>) -> Bool {
  if col.definition.not_null {
    return true
  }
  if table.rowid_alias != null and (table.rowid_alias ?? -1) == column_index {
    return false
  }
  positions[column_index] > 0 and (table.body.without_rowid or table.body.strict)
}

pure coll_name_to_value(name: Str) -> value.Collation? {
  let lower = lower_ascii(name)
  if lower == "binary" {
    value.Binary
  } else if lower == "nocase" {
    value.NoCase
  } else if lower == "rtrim" {
    value.RTrim
  } else {
    null
  }
}

pure our_index_by_name(table: schema.Table, name: Str) -> schema.Index? {
  let key = lower_ascii(name)
  var found: schema.Index? = null
  for ix in table.indexes {
    if lower_ascii(ix.name) == key {
      found = ix
    }
  }
  found
}

pure synthetic_for(table: schema.Table) -> schema.Index? {
  if !table.body.without_rowid {
    return null
  }
  var found: schema.Index? = null
  for ix in table.indexes {
    if ix.automatic and ix.root_page == table.root_page {
      found = ix
    }
  }
  found
}

pure compare_value_lists(expected: List[value.Value], actual: List[value.Value]) -> Bool {
  if expected.len() != actual.len() {
    return false
  }
  for i in range(expected.len()) {
    if !same_value(expected[i], actual[i]) {
      return false
    }
  }
  true
}

proc verify_index(label: Str, cat: catalog.Catalog, table: schema.Table, ix: schema.Index, db) -> Result[Int] {
  var disagreements = 0
  if lower_ascii(ix.table) != lower_ascii(table.name) {
    disagreements += 1
    print f"{label}: index {ix.name} table mismatch"
  }
  let roots = db.query("SELECT rootpage, sql FROM sqlite_schema WHERE type='index' AND name=" + sql_str(ix.name) + " LIMIT 1")?.rows
  if roots.len() == 0 {
    let synthetic = table.body.without_rowid and ix.automatic and ix.root_page == table.root_page
    if !synthetic {
      disagreements += 1
      print f"{label}: index {ix.name} has no schema row and is not a synthetic primary key"
    } else if ix.sql != null {
      disagreements += 1
      print f"{label}: synthetic index {ix.name} carries sql"
    }
  } else {
    let root_row = roots[0]
    if int_cell(root_row[0]) != ix.root_page {
      disagreements += 1
      print f"{label}: index {ix.name} root {ix.root_page} != {int_cell(root_row[0])}"
    }
    let oracle_sql = opt_text_cell(root_row[1])
    if !oracle_sql.present {
      if ix.sql != null {
        disagreements += 1
        print f"{label}: index {ix.name} oracle sql is NULL"
      }
    } else if ix.sql == null or ix.sql != oracle_sql.text {
      disagreements += 1
      print f"{label}: index {ix.name} sql mismatch"
    }
  }
  let xinfo = db.query("SELECT * FROM pragma_index_xinfo(" + sql_str(ix.name) + ") ORDER BY seqno")?.rows
  let synthetic = table.body.without_rowid and ix.automatic and ix.root_page == table.root_page
  let primary = synthetic_for(table)
  let primary_index = primary ?? dummy_index()
  var expected_tail_cids: List[Int] = []
  if synthetic {
    for i in range(table.columns.len()) {
      var in_pk = false
      for key in primary_index.keys {
        if (key.column ?? -1) == i {
          in_pk = true
        }
      }
      if !in_pk {
        expected_tail_cids += [i]
      }
    }
  } else if table.body.without_rowid {
    for key in primary_index.keys {
      var covered = false
      for existing in ix.keys {
        let left_col = existing.column ?? -99
        let right_col = key.column ?? -98
        if left_col == right_col and existing.collation == key.collation {
          covered = true
        }
      }
      if !covered {
        expected_tail_cids += [key.column ?? -1]
      }
    }
  } else {
    expected_tail_cids += [-1]
  }
  let effective = catalog.index_key_parts(table, ix)?
  let key_count = ix.keys.len()
  let tail_parts = effective[key_count..]
  var key_pos = 0
  var tail_pos = 0
  var synthetic_data_pos = 0
  for row in xinfo {
    let cid = int_cell(row[1])
    let is_key = int_cell(row[5]) == 1
    let desc = int_cell(row[3]) == 1
    let coll_text = text_cell(row[4])
    let coll = coll_name_to_value(coll_text)
    if is_key {
      if key_pos >= ix.keys.len() {
        disagreements += 1
        print f"{label}: index {ix.name} has extra key column {key_pos}"
      } else {
        let key = ix.keys[key_pos]
        if cid >= 0 {
          if key.column == null or (key.column ?? -1) != cid {
            disagreements += 1
            print f"{label}: index {ix.name} key {key_pos} column mismatch"
          }
        } else if cid == -2 {
          if key.column != null {
            disagreements += 1
            print f"{label}: index {ix.name} key {key_pos} should be an expression"
          }
        } else {
          disagreements += 1
          print f"{label}: index {ix.name} key {key_pos} unexpected cid {cid}"
        }
        if key.descending != desc {
          disagreements += 1
          print f"{label}: index {ix.name} key {key_pos} desc mismatch"
        }
        if coll == null or key.collation != coll {
          disagreements += 1
          print f"{label}: index {ix.name} key {key_pos} collation {coll_text} mismatch"
        }
        match key.expr {
          ast.Column(reference) => if cid >= 0 and lower_ascii(reference.name) != lower_ascii(text_cell(row[2])) {
            disagreements += 1
            print f"{label}: index {ix.name} key {key_pos} column name mismatch"
          },
          else => {}
        }
      }
      key_pos += 1
    } else if synthetic {
      if synthetic_data_pos >= expected_tail_cids.len() {
        disagreements += 1
        print f"{label}: synthetic index {ix.name} has extra storage column"
      } else {
        let expected_cid = expected_tail_cids[synthetic_data_pos]
        if cid != expected_cid {
          disagreements += 1
          print f"{label}: synthetic index {ix.name} storage column order mismatch"
        }
        var expected_coll = value.Binary
        if cid >= 0 and cid < table.columns.len() {
          expected_coll = table.columns[cid].collation
        }
        if desc or coll == null or coll != expected_coll {
          disagreements += 1
          print f"{label}: synthetic index {ix.name} storage column flags mismatch"
        }
      }
      synthetic_data_pos += 1
    } else {
      if tail_pos >= tail_parts.len() {
        disagreements += 1
        print f"{label}: index {ix.name} has extra appended column"
      } else {
        let part = tail_parts[tail_pos]
        let expected_cid = if tail_pos < expected_tail_cids.len() { expected_tail_cids[tail_pos] } else { -99 }
        if cid != expected_cid {
          disagreements += 1
          print f"{label}: index {ix.name} appended column {tail_pos} cid {cid} != {expected_cid}"
        }
        if part.descending != desc {
          disagreements += 1
          print f"{label}: index {ix.name} appended column {tail_pos} desc mismatch"
        }
        if coll == null or part.collation != coll {
          disagreements += 1
          print f"{label}: index {ix.name} appended column {tail_pos} collation mismatch"
        }
      }
      tail_pos += 1
    }
  }
  if key_pos != ix.keys.len() {
    disagreements += 1
    print f"{label}: index {ix.name} key count {key_pos} != {ix.keys.len()}"
  }
  if synthetic {
    if synthetic_data_pos != expected_tail_cids.len() {
      disagreements += 1
      print f"{label}: synthetic index {ix.name} storage column count mismatch"
    }
  } else if tail_pos != tail_parts.len() {
    disagreements += 1
    print f"{label}: index {ix.name} appended count {tail_pos} != {tail_parts.len()}"
  }
  Ok(disagreements)
}

proc verify_table(label: Str, cat: catalog.Catalog, snapshot, table: schema.Table, db, max_payload: Int) -> Result[Stats] {
  var stats = zero_stats()
  stats.tables = 1
  let positions = pk_positions(table)
  let column_rows = db.query("SELECT * FROM pragma_table_xinfo(" + sql_str(table.name) + ") ORDER BY cid")?.rows
  if column_rows.len() != table.columns.len() {
    stats.disagreements += 1
    print f"{label}: table {table.name} column count {table.columns.len()} != {column_rows.len()}"
  }
  let column_count = if column_rows.len() < table.columns.len() { column_rows.len() } else { table.columns.len() }
  for i in range(column_count) {
    let row = column_rows[i]
    let col = table.columns[i]
    stats.columns += 1
    if int_cell(row[0]) != i {
      stats.disagreements += 1
      print f"{label}: table {table.name} cid mismatch"
    }
    if text_cell(row[1]) != col.definition.name {
      stats.disagreements += 1
      print f"{label}: table {table.name} column {i} name {col.definition.name} != {text_cell(row[1])}"
    }
    let oracle_type = text_cell(row[2])
    let our_type = col.definition.declared_type ?? ""
    if oracle_type != our_type {
      stats.disagreements += 1
      print f"{label}: table {table.name} column {col.definition.name} type [{our_type}] != [{oracle_type}]"
    }
    let oracle_notnull = int_cell(row[3]) != 0
    if effective_notnull(table, i, col, positions) != oracle_notnull {
      stats.disagreements += 1
      print f"{label}: table {table.name} column {col.definition.name} notnull mismatch"
    }
    let oracle_default_opt = opt_text_cell(row[4])
    let oracle_default = if oracle_default_opt.present { oracle_default_opt.text } else { null }
    if oracle_default != col.definition.default_text {
      stats.disagreements += 1
      let our_default_text = col.definition.default_text ?? "<none>"
      let their_default_text = oracle_default ?? "<none>"
      print f"{label}: table {table.name} column {col.definition.name} default [{our_default_text}] != [{their_default_text}]"
    }
    if int_cell(row[5]) != positions[i] {
      stats.disagreements += 1
      print f"{label}: table {table.name} column {col.definition.name} pk {positions[i]} != {int_cell(row[5])}"
    }
    let oracle_hidden = int_cell(row[6]) != 0
    if oracle_hidden != col.hidden {
      stats.disagreements += 1
      print f"{label}: table {table.name} column {col.definition.name} hidden mismatch"
    }
  }
  let index_rows = db.query("SELECT * FROM pragma_index_list(" + sql_str(table.name) + ")")?.rows
  if index_rows.len() != table.indexes.len() {
    stats.disagreements += 1
    print f"{label}: table {table.name} index count {table.indexes.len()} != {index_rows.len()}"
  }
  for row in index_rows {
    let name = text_cell(row[1])
    let unique = int_cell(row[2]) != 0
    let origin = text_cell(row[3])
    let partial = int_cell(row[4]) != 0
    stats.indexes += 1
    let maybe = our_index_by_name(table, name)
    if maybe == null {
      stats.disagreements += 1
      print f"{label}: table {table.name} missing index {name}"
    } else {
      let ix = maybe ?? dummy_index()
      if ix.unique != unique {
        stats.disagreements += 1
        print f"{label}: index {name} unique mismatch"
      }
      let automatic = origin != "c"
      if ix.automatic != automatic {
        stats.disagreements += 1
        print f"{label}: index {name} automatic mismatch"
      }
      let oracle_origin = origin
      match cat.origins.get(lower_ascii(name)) {
        Ok(ours) => if ours != oracle_origin {
          stats.disagreements += 1
          print f"{label}: index {name} origin {ours} != {oracle_origin}"
        },
        Err(_) => {
          stats.disagreements += 1
          print f"{label}: index {name} has no recorded origin"
        }
      }
      if partial != (ix.filter != null) {
        stats.disagreements += 1
        print f"{label}: index {name} partial mismatch"
      }
      stats.disagreements += verify_index(label, cat, table, ix, db)?
    }
  }
  let oracle_rows = db.query(if table.body.without_rowid { "SELECT * FROM " + quote_ident(table.name) } else { "SELECT _rowid_, * FROM " + quote_ident(table.name) })?.rows
  var expected_rows: List[RowExpect] = []
  for oracle_row in oracle_rows {
    var expected_values: List[value.Value] = []
    if table.body.without_rowid {
      for cell in oracle_row {
        expected_values += [sql_cell_value(cell)]
      }
      expected_rows += [RowExpect(rowid: null, values: expected_values)]
    } else if oracle_row.len() > 0 {
      let oracle_rowid = int_cell(oracle_row[0])
      var j = 1
      while j < oracle_row.len() {
        expected_values += [sql_cell_value(oracle_row[j])]
        j += 1
      }
      expected_rows += [RowExpect(rowid: oracle_rowid, values: expected_values)]
    } else {
      stats.disagreements += 1
      print f"{label}: table {table.name} empty oracle row"
    }
  }
  var used_rows: List[Bool] = []
  for _ in range(expected_rows.len()) {
    used_rows += [false]
  }
  let stream_value = catalog.table_rows(cat, snapshot, table.name, max_payload)?
  var seen_rows = 0
  for our_row in stream_value {
    var matched = -1
    for i in range(expected_rows.len()) {
      if matched < 0 and !used_rows[i] {
        let expected = expected_rows[i]
        var same = compare_value_lists(expected.values, our_row.values)
        if expected.rowid == null {
          if our_row.rowid != null {
            same = false
          }
        } else if our_row.rowid == null or (our_row.rowid ?? -1) != (expected.rowid ?? -2) {
          same = false
        }
        if same {
          matched = i
        }
      }
    }
    if matched >= 0 {
      used_rows[matched] = true
    } else {
      stats.disagreements += 1
      var our_parts: List[Str] = []
      for v in our_row.values { our_parts += [shown_value(v)] }
      let our_text = our_parts.join("|")
      print f"{label}: table {table.name} has an unexpected native row [{our_text}]"
    }
    seen_rows += 1
  }
  if seen_rows != expected_rows.len() {
    stats.disagreements += 1
    print f"{label}: table {table.name} row count {seen_rows} != {expected_rows.len()}"
  }
  var missing_rows = 0
  for i in range(expected_rows.len()) {
    if !used_rows[i] {
      missing_rows += 1
    }
  }
  if missing_rows > 0 {
    stats.disagreements += 1
    print f"{label}: table {table.name} missed {missing_rows} oracle rows"
  }
  stats.rows += expected_rows.len()
  Ok(stats)
}

pure shown_value(item: value.Value) -> Str {
  match item {
    value.SqlNull => "NULL"
    value.SqlInt(n) => f"i:{n}"
    value.SqlReal(r) => f"r:{r}"
    value.SqlText(t) => "t:" + t.decode_lossy()
    value.SqlBlob(b) => "b:" + b.hex()
  }
}

proc verify_database(label: Str, path: Path, max_payload: Int) -> Result[Stats] {
  let snapshot = source.open_quiescent(path)?
  let cat = catalog.load_catalog(snapshot, lim())?
  let db = sqlite.open(path)?
  defer { db.close() }
  var stats = zero_stats()
  let version_rows = db.query("PRAGMA schema_version")?.rows
  if version_rows.len() != 1 or int_cell(version_rows[0][0]) != cat.schema.cookie {
    stats.disagreements += 1
    print f"{label}: schema cookie mismatch"
  }
  let oracle_tables = db.query("SELECT name FROM sqlite_schema WHERE type='table'")?.rows
  if oracle_tables.len() != cat.schema.tables.len() {
    stats.disagreements += 1
    print f"{label}: table count {cat.schema.tables.len()} != {oracle_tables.len()}"
  }
  for row in oracle_tables {
    let name = text_cell(row[0])
    match cat.schema.tables.get(lower_ascii(name)) {
      Ok(table) => {
        stats = add_stats(stats, verify_table(label, cat, snapshot, table, db, max_payload)?)
      },
      Err(_) => {
        stats.disagreements += 1
        print f"{label}: missing native table {name}"
      }
    }
  }
  let oracle_views = db.query("SELECT name, sql FROM sqlite_schema WHERE type='view'")?.rows
  if oracle_views.len() != cat.schema.views.len() {
    stats.disagreements += 1
    print f"{label}: view count {cat.schema.views.len()} != {oracle_views.len()}"
  }
  for row in oracle_views {
    let name = text_cell(row[0])
    let sql_text = text_cell(row[1])
    stats.views += 1
    match cat.schema.views.get(lower_ascii(name)) {
      Ok(view) => if view.sql != sql_text {
        stats.disagreements += 1
        print f"{label}: view {name} sql mismatch"
      },
      Err(_) => {
        stats.disagreements += 1
        print f"{label}: missing native view {name}"
      }
    }
  }
  let oracle_triggers = db.query("SELECT name, tbl_name, sql FROM sqlite_schema WHERE type='trigger'")?.rows
  if oracle_triggers.len() != cat.schema.triggers.len() {
    stats.disagreements += 1
    print f"{label}: trigger count {cat.schema.triggers.len()} != {oracle_triggers.len()}"
  }
  for row in oracle_triggers {
    let name = text_cell(row[0])
    let tbl_name = text_cell(row[1])
    let sql_text = text_cell(row[2])
    stats.triggers += 1
    match cat.schema.triggers.get(lower_ascii(name)) {
      Ok(trigger) => {
        if trigger.sql != sql_text {
          stats.disagreements += 1
          print f"{label}: trigger {name} sql mismatch"
        }
        if lower_ascii(trigger.definition.table.name) != lower_ascii(tbl_name) {
          stats.disagreements += 1
          print f"{label}: trigger {name} table mismatch"
        }
      },
      Err(_) => {
        stats.disagreements += 1
        print f"{label}: missing native trigger {name}"
      }
    }
  }
  print f"{label}: tables={stats.tables} columns={stats.columns} indexes={stats.indexes} rows={stats.rows} views={stats.views} triggers={stats.triggers} disagreements={stats.disagreements}"
  Ok(stats)
}

proc exec_statements(db, statements: List[Str]) -> Result[Unit] {
  for statement in statements {
    let _ = db.execute(statement)?
  }
  Ok(())
}

proc build_synthetic(path: Path, page_size: Int) -> Result[Unit] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute("PRAGMA page_size=" + f"{page_size}")?
  let statements: List[Str] = [
    "CREATE TABLE alias_cases(id INTEGER PRIMARY KEY, note TEXT)",
    "INSERT INTO alias_cases VALUES (5, 'five'), (10, 'ten')",
    "CREATE TABLE desc_pk(x INTEGER PRIMARY KEY DESC, y TEXT UNIQUE)",
    "INSERT INTO desc_pk VALUES (3, 'c'), (1, 'a')",
    "CREATE TABLE table_pk_desc(x INTEGER, y INT, PRIMARY KEY(x DESC))",
    "INSERT INTO table_pk_desc VALUES (11, 1), (7, 2)",
    "CREATE TABLE quoted_pk(x \"INTEGER\" PRIMARY KEY, y text)",
    "INSERT INTO quoted_pk VALUES (20, 'a'), (21, 'b')",
    "CREATE TABLE int_not_alias(x INT PRIMARY KEY, y TEXT)",
    "INSERT INTO int_not_alias VALUES (1, 'a'), (2, 'b')",
    "CREATE TABLE multi_pk(a TEXT COLLATE NOCASE, b INT, c TEXT, PRIMARY KEY(a, b), UNIQUE(b, c))",
    "INSERT INTO multi_pk VALUES ('A', 1, 'x'), ('a', 2, 'y'), ('B', 3, 'x')",
    "CREATE TABLE auto_order(a TEXT UNIQUE, b TEXT, UNIQUE(b), PRIMARY KEY(a))",
    "INSERT INTO auto_order VALUES ('a1', 'b1'), ('a2', 'b2')",
    "CREATE TABLE dup_unique(a TEXT, b INT, UNIQUE(a), UNIQUE(a), UNIQUE(a, b), UNIQUE(a, b DESC))",
    "INSERT INTO dup_unique VALUES ('x', 1), ('y', 2), ('z', 3)",
    "CREATE TABLE coll_mix(a TEXT COLLATE NOCASE, b TEXT COLLATE RTRIM, c TEXT, UNIQUE(a), UNIQUE(a COLLATE BINARY), UNIQUE(b))",
    "CREATE INDEX coll_idx ON coll_mix(c COLLATE NOCASE, a)",
    "CREATE UNIQUE INDEX partial_idx ON coll_mix(c) WHERE c IS NOT NULL AND c <> ''",
    "CREATE INDEX expr_idx ON coll_mix(lower(c))",
    "INSERT INTO coll_mix VALUES ('Alpha', 'x ', 'A'), ('beta', 'y', 'B'), ('Gamma', 'z', 'C'), ('delta', 'w', NULL)",
    "CREATE TABLE real_mix(id INTEGER PRIMARY KEY, r REAL, t TEXT, b BLOB, n NUMERIC, i INTEGER)",
    "INSERT INTO real_mix(id, r, t, b, n, i) VALUES (1, 5, 42, x'00ff', 3.0, '12'), (2, -0.5, '42', NULL, '3.5', 'abc'), (3, 1e100, 3.25, x'', '1e2', 7.0), (4, NULL, '', x'010203', NULL, NULL)",
    "CREATE TABLE wr(a TEXT COLLATE NOCASE, b INT, c TEXT, d REAL, PRIMARY KEY(c DESC, a)) WITHOUT ROWID",
    "CREATE INDEX wr_b ON wr(b)",
    "CREATE UNIQUE INDEX wr_bc ON wr(a COLLATE RTRIM, b)",
    "CREATE INDEX wr_expr ON wr(lower(c))",
    "INSERT INTO wr VALUES ('a', 1, 'c', 1.5), ('b', 2, 'b', 2.5), ('c', 3, 'a', -1.0)",
    "CREATE TABLE wr_cover(a INT, b TEXT, c TEXT COLLATE NOCASE, d TEXT, PRIMARY KEY(a DESC, c)) WITHOUT ROWID",
    "CREATE INDEX wr_cover_c ON wr_cover(c COLLATE NOCASE, b)",
    "CREATE INDEX wr_cover_d ON wr_cover(d)",
    "CREATE UNIQUE INDEX wr_cover_b ON wr_cover(b)",
    "CREATE INDEX wr_cover_other ON wr_cover(c COLLATE BINARY)",
    "INSERT INTO wr_cover VALUES (1, 'b1', 'C1', 'd1'), (2, 'b2', 'c2', 'd2')",
    "CREATE TABLE wr_merge(a TEXT UNIQUE, b TEXT, PRIMARY KEY(a DESC)) WITHOUT ROWID",
    "INSERT INTO wr_merge VALUES ('m1', 'x'), ('m2', 'y')",
    "CREATE TABLE strict_t(id INTEGER PRIMARY KEY, a TEXT NOT NULL, b REAL, c BLOB, d ANY) STRICT",
    "INSERT INTO strict_t VALUES (1, 'x', 1.5, x'0a', 7), (2, 'y', 2, x'', 'anything'), (3, 'z', -0.25, NULL, x'ff')",
    "CREATE TABLE wr_strict(a TEXT, b INT, c REAL, PRIMARY KEY(a, b)) STRICT, WITHOUT ROWID",
    "INSERT INTO wr_strict VALUES ('a', 1, 1.5), ('b', 2, 2.0)",
    "CREATE TABLE wr_int_pk(c0 INTEGER NOT NULL, c1 INT UNIQUE, PRIMARY KEY(c0), UNIQUE(c1, c0), UNIQUE(c0)) WITHOUT ROWID",
    "INSERT INTO wr_int_pk VALUES (1, 'a'), (2, 'b')",
    "CREATE TABLE wr_int_coll(c0 INTEGER COLLATE RTRIM NOT NULL, PRIMARY KEY(c0 COLLATE BINARY)) WITHOUT ROWID",
    "INSERT INTO wr_int_coll VALUES (10), (20)",
    "CREATE TABLE seq_tbl(id INTEGER PRIMARY KEY AUTOINCREMENT, v TEXT)",
    "INSERT INTO seq_tbl(v) VALUES ('one'), ('two')",
    "CREATE TABLE stat_tbl(a TEXT, b INT)",
    "INSERT INTO stat_tbl VALUES ('x', 1), ('y', 2), ('z', 3)",
    "CREATE VIEW v1 AS SELECT a, b FROM wr ORDER BY a",
    "CREATE VIEW v2 AS SELECT id, a, b FROM strict_t WHERE a IS NOT NULL",
    "CREATE TRIGGER tr1 AFTER INSERT ON stat_tbl BEGIN UPDATE stat_tbl SET b = b + 0 WHERE rowid = NEW.rowid; END",
    "CREATE TRIGGER tr2 BEFORE DELETE ON seq_tbl WHEN OLD.v IS NOT NULL BEGIN SELECT RAISE(IGNORE); END",
    "CREATE INDEX real_desc ON real_mix(r DESC, t COLLATE NOCASE)",
    "CREATE TABLE catas AS SELECT 1 AS a, 'x' AS b",
    "CREATE TABLE empty_t(a TEXT)",
    "CREATE TABLE \"Mixed Name\"(\"Col A\" INTEGER PRIMARY KEY, \"b\" TEXT UNIQUE)",
    "INSERT INTO \"Mixed Name\" VALUES (1, 'x'), (2, 'y')",
    "CREATE TABLE quoted_type(x \"INTEGER\" PRIMARY KEY, y text)",
    "INSERT INTO quoted_type VALUES (1, 'p'), (2, 'q')",
    "CREATE TABLE o1(x TEXT UNIQUE PRIMARY KEY DESC)",
    "INSERT INTO o1 VALUES ('u1'), ('u2')",
    "CREATE TABLE o2(x TEXT PRIMARY KEY DESC UNIQUE)",
    "INSERT INTO o2 VALUES ('v1'), ('v2')",
    "CREATE TABLE untyped(a, b)",
    "INSERT INTO untyped VALUES (1, 'x'), (NULL, 2.5)",
    "CREATE TABLE defaults(a, b DEFAULT 5, c DEFAULT 'z', d DEFAULT (1 + 2), e REAL DEFAULT 1.5)",
    "INSERT INTO defaults DEFAULT VALUES",
    "INSERT INTO defaults(a) VALUES (7)",
    "CREATE TABLE e1(x TEXT UNIQUE, PRIMARY KEY(x DESC))",
    "INSERT INTO e1 VALUES ('e1a'), ('e1b')",
    "CREATE TABLE e2(x TEXT, PRIMARY KEY(x DESC), UNIQUE(x))",
    "INSERT INTO e2 VALUES ('e2a'), ('e2b')",
    "CREATE TABLE fk_parent(id TEXT PRIMARY KEY)",
    "CREATE TABLE fk_child(id INTEGER PRIMARY KEY, pid TEXT REFERENCES fk_parent(id) ON DELETE CASCADE)",
    "INSERT INTO fk_parent VALUES ('p1')",
    "INSERT INTO fk_child VALUES (1, 'p1')",
  ]
  exec_statements(db, statements)?
  let _ = db.execute("ANALYZE")?
  Ok(())
}

proc build_altered(path: Path, page_size: Int) -> Result[Unit] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute("PRAGMA page_size=" + f"{page_size}")?
  let statements: List[Str] = [
    "CREATE TABLE t(a TEXT, b INTEGER, c TEXT, d REAL DEFAULT 0)",
    "INSERT INTO t VALUES ('one', 1, 'x', 1.25)",
    "ALTER TABLE t ADD COLUMN e INTEGER DEFAULT 42",
    "INSERT INTO t(a, b, c) VALUES ('two', 2, 'y')",
    "CREATE INDEX t_b_idx ON t(b)",
    "ALTER TABLE t RENAME COLUMN b TO bee",
    "ALTER TABLE t ADD COLUMN f TEXT DEFAULT 'def'",
    "INSERT INTO t(a, bee, c) VALUES ('three', 3, 'z')",
    "ALTER TABLE t ADD COLUMN g REAL DEFAULT 3",
    "ALTER TABLE t ADD COLUMN h BLOB DEFAULT x'0102'",
    "ALTER TABLE t ADD COLUMN i INTEGER DEFAULT -7",
    "INSERT INTO t(a, bee, c) VALUES ('four', 4, 'w')",
    "ALTER TABLE t RENAME TO t_altered",
    "ALTER TABLE t_altered DROP COLUMN c",
    "CREATE INDEX t_a_idx ON t_altered(a)",
    "INSERT INTO t_altered(a, bee) VALUES ('five', 5)",
    "CREATE TABLE w(a TEXT, b INT, PRIMARY KEY(a, b)) WITHOUT ROWID",
    "INSERT INTO w VALUES ('k1', 1), ('k2', 2)",
    "ALTER TABLE w ADD COLUMN c TEXT DEFAULT 'z'",
    "INSERT INTO w VALUES ('k3', 3, 'y')",
    "ALTER TABLE w RENAME COLUMN b TO bb",
    "CREATE TABLE d(a INTEGER PRIMARY KEY, b TEXT, c INT)",
    "INSERT INTO d VALUES (1, 'a', 10), (2, 'b', 20)",
    "ALTER TABLE d DROP COLUMN c",
    "INSERT INTO d VALUES (3, 'c')",
  ]
  exec_statements(db, statements)?
  Ok(())
}

type ReplayOutcome = {statements: Int, skipped: Int}

proc replay_database(name: Str, path: Path, page_size: Int) -> Result[ReplayOutcome] {
  let text = (p"dev/inventory/replay" / (name + ".sql")).read_text()?
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute("PRAGMA page_size=" + f"{page_size}")?
  var rest = text
  var count = 0
  var skipped = 0
  loop {
    match parser.parse_next(rest, lim()) {
      Ok(maybe) => {
        if maybe == null {
          break
        }
        let parsed = maybe ?? ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
        rest = parsed.tail
        count += 1
        match parsed.statement {
          ast.Query(_) => { skipped += 1 },
          ast.RunPragma(_) => { skipped += 1 },
          ast.MakeVirtual(_) => { skipped += 1 },
          else => {
            let outcome = db.execute(parsed.text)
            match outcome {
              Ok(_) => {},
              Err(error) => {
                if error.message.find("result columns") != null {
                  let _ = db.query(parsed.text)?
                } else {
                  return Err(error)
                }
              }
            }
          }
        }
      },
      Err(_) => {
        let semi = rest.find(";")
        if semi == null {
          break
        }
        let offset = semi ?? 0
        let raw = rest.byte_slice(offset: 0, length: offset)
        rest = rest.byte_slice(offset: offset + 1, length: rest.byte_len() - offset - 1)
        let trimmed = raw.trim()
        if trimmed.byte_len() > 0 {
          count += 1
          let outcome = db.execute(trimmed)
          match outcome {
            Ok(_) => {},
            Err(error) => {
              if error.message.find("result columns") != null {
                let _ = db.query(trimmed)?
              } else {
                return Err(error)
              }
            }
          }
        }
      }
    }
  }
  Ok(ReplayOutcome(statements: count, skipped: skipped))
}

type GenCol = {name: Str, type_sql: Str, kind: Int, unique_flag: Bool, notnull_flag: Bool, collation_sql: Str, default_sql: Str?}
type GenOutcome = {state: Int, create_sql: Str, inserts: List[Str]}

const GEN_NONSTRICT_TYPES: List[Str] = ["", "INT", "INTEGER", "TEXT", "REAL", "BLOB", "NUMERIC", "DECIMAL(5,2)", "VARCHAR(20)", "unsigned big int", "double precision", "\"INTEGER\""]
const GEN_STRICT_TYPES: List[Str] = ["INT", "INTEGER", "integer", "REAL", "Text", "TEXT", "BLOB", "ANY"]
const GEN_DEFAULTS: List[Str] = ["0", "1", "-7", "3.5", "'d'", "x'0102'", "NULL"]
const GEN_COLLATIONS: List[Str] = ["NOCASE", "RTRIM", "BINARY"]

pure advance(seed: Int) -> Int {
  let next = (seed * 1103515245 + 12345) % 2147483648
  if next < 0 { next + 2147483648 } else { next }
}

pure clean_type_sql(type_sql: Str) -> Str {
  lower_ascii(type_sql.replace("\"", with: "").trim())
}

pure strict_type_kind(type_sql: Str) -> Int {
  let lower = clean_type_sql(type_sql)
  if lower == "int" or lower == "integer" {
    0
  } else if lower == "real" {
    1
  } else if lower == "text" {
    2
  } else if lower == "blob" {
    3
  } else {
    4
  }
}

pure type_is_integer(type_sql: Str) -> Bool {
  clean_type_sql(type_sql) == "integer"
}

pure generate_table(table_index: Int, seed_in: Int) -> GenOutcome {
  var seed = seed_in
  seed = advance(seed)
  let strict = seed % 4 == 0
  seed = advance(seed)
  let without_rowid = seed % 3 == 0
  seed = advance(seed)
  let ncols = 1 + seed % 5
  var cols: List[GenCol] = []
  for i in range(ncols) {
    seed = advance(seed)
    let type_choice = if strict { GEN_STRICT_TYPES[seed % GEN_STRICT_TYPES.len()] } else { GEN_NONSTRICT_TYPES[seed % GEN_NONSTRICT_TYPES.len()] }
    let kind = strict_type_kind(type_choice)
    seed = advance(seed)
    let unique_flag = seed % 4 == 0
    seed = advance(seed)
    let notnull_flag = seed % 4 == 0
    seed = advance(seed)
    let coll_pick = seed % 5
    var collation_sql = ""
    if coll_pick == 2 {
      collation_sql = "COLLATE NOCASE"
    } else if coll_pick == 3 {
      collation_sql = "COLLATE RTRIM"
    } else if coll_pick == 4 {
      collation_sql = "COLLATE BINARY"
    }
    var default_sql: Str? = null
    if !strict {
      seed = advance(seed)
      if seed % 5 == 0 {
        seed = advance(seed)
        default_sql = GEN_DEFAULTS[seed % GEN_DEFAULTS.len()]
      }
    }
    cols += [GenCol(name: "c" + f"{i}", type_sql: type_choice, kind: kind, unique_flag: unique_flag, notnull_flag: notnull_flag, collation_sql: collation_sql, default_sql: default_sql)]
  }
  seed = advance(seed)
  var pk_mode = seed % 4
  if without_rowid and pk_mode == 0 {
    seed = advance(seed)
    pk_mode = 1 + seed % 2
  }
  if pk_mode == 3 and ncols < 2 {
    pk_mode = 2
  }
  var pk_col = -1
  var pk_desc = false
  var unique_before_pk = false
  var pk_c1 = -1
  var pk_c2 = -1
  var pk_c1_desc = false
  var pk_c1_coll = ""
  if pk_mode == 1 {
    seed = advance(seed)
    pk_col = seed % ncols
    seed = advance(seed)
    pk_desc = seed % 3 == 0
    seed = advance(seed)
    unique_before_pk = seed % 2 == 0
  } else if pk_mode == 2 {
    seed = advance(seed)
    pk_col = seed % ncols
    seed = advance(seed)
    pk_desc = seed % 2 == 0
    seed = advance(seed)
    if seed % 3 == 0 {
      seed = advance(seed)
      pk_c1_coll = GEN_COLLATIONS[seed % GEN_COLLATIONS.len()]
    }
  } else if pk_mode == 3 {
    seed = advance(seed)
    pk_c1 = seed % ncols
    seed = advance(seed)
    let offset = 1 + seed % (ncols - 1)
    pk_c2 = (pk_c1 + offset) % ncols
    seed = advance(seed)
    pk_c1_desc = seed % 2 == 0
    seed = advance(seed)
    if seed % 3 == 0 {
      seed = advance(seed)
      pk_c1_coll = GEN_COLLATIONS[seed % GEN_COLLATIONS.len()]
    }
  }
  var table_uniques: List[List[Int]] = []
  seed = advance(seed)
  let unique_count = seed % 3
  for _ in range(unique_count) {
    seed = advance(seed)
    if ncols >= 2 and seed % 2 == 0 {
      seed = advance(seed)
      let a = seed % ncols
      seed = advance(seed)
      let offset = 1 + seed % (ncols - 1)
      let b = (a + offset) % ncols
      table_uniques += [[a, b]]
    } else {
      seed = advance(seed)
      table_uniques += [[seed % ncols]]
    }
  }
  seed = advance(seed)
  if seed % 4 == 0 and table_uniques.len() > 0 {
    table_uniques += [table_uniques[0]]
  }
  seed = advance(seed)
  let has_check = seed % 3 == 0
  var must_nonnull: List[Bool] = []
  for _ in range(ncols) {
    must_nonnull += [false]
  }
  for i in range(ncols) {
    if cols[i].unique_flag or cols[i].notnull_flag {
      must_nonnull[i] = true
    }
  }
  if pk_mode == 1 or pk_mode == 2 {
    must_nonnull[pk_col] = true
  } else if pk_mode == 3 {
    must_nonnull[pk_c1] = true
    must_nonnull[pk_c2] = true
  }
  for unique_cols in table_uniques {
    for idx in unique_cols {
      must_nonnull[idx] = true
    }
  }
  var column_sqls: List[Str] = []
  for i in range(ncols) {
    let col = cols[i]
    var pieces: List[Str] = [col.name]
    if col.type_sql.byte_len() > 0 {
      pieces += [col.type_sql]
    }
    if col.collation_sql.byte_len() > 0 {
      pieces += [col.collation_sql]
    }
    var constraints: List[Str] = []
    if pk_mode == 1 and pk_col == i {
      var pk_clause = "PRIMARY KEY"
      if pk_desc {
        pk_clause = "PRIMARY KEY DESC"
      }
      if col.unique_flag and unique_before_pk {
        constraints += ["UNIQUE", pk_clause]
      } else if col.unique_flag {
        constraints += [pk_clause, "UNIQUE"]
      } else {
        constraints += [pk_clause]
      }
    } else if col.unique_flag {
      constraints += ["UNIQUE"]
    }
    if col.notnull_flag {
      constraints += ["NOT NULL"]
    }
    if col.default_sql != null {
      constraints += ["DEFAULT " + (col.default_sql ?? "")]
    }
    for clause in constraints {
      pieces += [clause]
    }
    column_sqls += [pieces.join(" ")]
  }
  var table_parts: List[Str] = []
  if pk_mode == 2 {
    var key = cols[pk_col].name
    if pk_c1_coll.byte_len() > 0 {
      key = key + " COLLATE " + pk_c1_coll
    }
    if pk_desc {
      key = key + " DESC"
    }
    table_parts += ["PRIMARY KEY(" + key + ")"]
  } else if pk_mode == 3 {
    var key1 = cols[pk_c1].name
    if pk_c1_coll.byte_len() > 0 {
      key1 = key1 + " COLLATE " + pk_c1_coll
    }
    if pk_c1_desc {
      key1 = key1 + " DESC"
    }
    let key2 = cols[pk_c2].name
    table_parts += ["PRIMARY KEY(" + key1 + ", " + key2 + ")"]
  }
  for unique_cols in table_uniques {
    var names: List[Str] = []
    for idx in unique_cols {
      names += [cols[idx].name]
    }
    table_parts += ["UNIQUE(" + names.join(", ") + ")"]
  }
  if has_check {
    table_parts += ["CHECK(" + cols[0].name + " >= -1000)"]
  }
  var all_parts = column_sqls
  for part in table_parts {
    all_parts += [part]
  }
  var suffix = ""
  if strict and without_rowid {
    suffix = " STRICT, WITHOUT ROWID"
  } else if strict {
    suffix = " STRICT"
  } else if without_rowid {
    suffix = " WITHOUT ROWID"
  }
  let table_name = "g_" + f"{table_index}"
  let create_sql = "CREATE TABLE " + table_name + "(" + all_parts.join(", ") + ")" + suffix
  seed = advance(seed)
  let row_count = 2 + seed % 3
  var inserts: List[Str] = []
  var column_names: List[Str] = []
  for col in cols {
    column_names += [col.name]
  }
  for ri in range(row_count) {
    var values: List[Str] = []
    for i in range(ncols) {
      let col = cols[i]
      seed = advance(seed)
      let use_null = !must_nonnull[i] and seed % 9 == 0
      if use_null {
        values += ["NULL"]
      } else {
        var kind = 0
        if strict {
          if col.kind == 4 {
            seed = advance(seed)
            kind = seed % 4
          } else {
            kind = col.kind
          }
        } else if pk_col == i and (pk_mode == 1 or pk_mode == 2) and !without_rowid and type_is_integer(col.type_sql) {
          kind = 0
        } else {
          seed = advance(seed)
          kind = seed % 4
        }
        if kind == 0 {
          let number = (ri + 1) * 1000 + i * 37 + table_index % 13 + 1
          values += [f"{number}"]
        } else if kind == 1 {
          values += [f"{ri + 1}.{i + 1}"]
        } else if kind == 2 {
          values += ["'t" + f"{ri}_{i}" + "'"]
        } else {
          let blob = bytes.from_ints([ri + 1, i + 1, 255]) ?? bytes.from_text("")
          values += ["x'" + blob.hex() + "'"]
        }
      }
    }
    inserts += ["INSERT INTO " + table_name + "(" + column_names.join(", ") + ") VALUES (" + values.join(", ") + ")"]
  }
  GenOutcome(state: seed, create_sql: create_sql, inserts: inserts)
}

proc build_generated(path: Path, page_size: Int, table_count: Int, seed_start: Int) -> Result[Int] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute("PRAGMA page_size=" + f"{page_size}")?
  let _ = db.execute("BEGIN")?
  var state = seed_start
  for t in range(table_count) {
    let outcome = generate_table(t, state)
    state = outcome.state
    match db.execute(outcome.create_sql) {
      Ok(_) => {},
      Err(error) => {
        print f"generated create failed: {outcome.create_sql}: {error.message}"
        return Err(error)
      }
    }
    for insert_sql in outcome.inserts {
      match db.execute(insert_sql) {
        Ok(_) => {},
        Err(error) => {
          print f"generated insert failed: {insert_sql}: {error.message}"
          return Err(error)
        }
      }
    }
  }
  let _ = db.execute("COMMIT")?
  Ok(table_count)
}

proc check_utf16(dir: Path) -> Result[Bool] {
  let path = dir / "utf16.db"
  let db = sqlite.open(path)?
  let _ = db.execute("PRAGMA encoding='UTF-16le'")?
  let _ = db.execute("CREATE TABLE t(a TEXT)")?
  let _ = db.execute("INSERT INTO t VALUES ('x')")?
  db.close()
  let outcome = source.open_quiescent(path)
  let refused = match outcome {
    Err(failure.DbError.Unsupported {feature, message}) => feature == "text encoding" and message.find("UTF-16") != null,
    else => false
  }
  assert refused, "UTF-16 database must be refused by name"
  Ok(true)
}

proc check_schema_format(dir: Path) -> Result[Bool] {
  let path = dir / "format5.db"
  let db = sqlite.open(path)?
  let _ = db.execute("CREATE TABLE t(a INTEGER)")?
  let _ = db.execute("INSERT INTO t VALUES (1)")?
  db.close()
  let marker = bytes.from_ints([0, 0, 0, 5])?
  let _ = bytes.write_at(path, offset: 44, data: marker, regular: true)?
  let outcome = source.open_quiescent(path)
  let refused = match outcome {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "schema format",
    else => false
  }
  assert refused, "schema format 5 must be refused by name"
  let probe = sqlite.open(path)?
  let sqlite_outcome = probe.query("SELECT * FROM t")
  let sqlite_message = match sqlite_outcome {
    Ok(_) => "",
    Err(error) => error.message
  }
  probe.close()
  assert sqlite_message.find("unsupported file format") != null, "SQLite also refuses schema format 5"
  Ok(true)
}

proc check_unsupported_objects(dir: Path) -> Result[Stats] {
  let path = dir / "unsupported.db"
  let db = sqlite.open(path)?
  let _ = db.execute("CREATE TABLE keep(x INTEGER)")?
  let _ = db.execute("INSERT INTO keep VALUES (7)")?
  let _ = db.execute("CREATE TABLE gen(a INT, b INT GENERATED ALWAYS AS (a + 1) VIRTUAL)")?
  let _ = db.execute("INSERT INTO gen(a) VALUES (1)")?
  let _ = db.execute("CREATE VIRTUAL TABLE ft USING fts5(a, b UNINDEXED)")?
  let _ = db.execute("INSERT INTO ft VALUES ('hello', 'tag')")?
  let _ = db.execute("CREATE VIRTUAL TABLE rt USING rtree(id, minx, maxx, miny, maxy)")?
  let _ = db.execute("CREATE TABLE coll(x TEXT)")?
  let _ = db.execute("INSERT INTO coll VALUES ('c')")?
  let _ = db.execute("PRAGMA writable_schema=ON")?
  let _ = db.execute("UPDATE sqlite_schema SET sql='CREATE TABLE coll(x TEXT COLLATE CUSTOM)' WHERE name='coll'")?
  let _ = db.execute("PRAGMA writable_schema=OFF")?
  db.close()
  let snapshot = source.open_quiescent(path)?
  let cat = catalog.load_catalog(snapshot, lim())?
  let shared = catalog.load(snapshot, lim())?
  assert shared.tables.len() == cat.schema.tables.len(), "load returns the supported schema subset"
  let keep_rows = catalog.table_rows(cat, snapshot, "keep", 10000000)?
  var seen: List[schema.Row] = []
  for row in keep_rows {
    seen += [row]
  }
  assert seen.len() == 1 and same_value(seen[0].values[0], value.SqlInt(7)), "supported table stays readable beside unsupported objects"
  let gen_outcome = catalog.find_table(cat, "gen")
  let gen_ok = match gen_outcome {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "generated column",
    else => false
  }
  assert gen_ok, "generated column fails Unsupported naming the feature"
  let ft_found = catalog.find_table(cat, "ft")?
  assert ft_found != null, "fts5 virtual table loads as a supported table"
  let ft_table = ft_found ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
  assert ft_table.root_page == 0 and ft_table.columns.len() == 2, "fts5 columns resolve"
  assert ft_table.columns[0].definition.name == "a" and ft_table.columns[1].definition.name == "b", "fts5 column names"
  assert ft_table.columns[0].affinity == value.BlobAffinity and ft_table.columns[0].collation == value.Binary, "fts5 columns have no affinity"
  let rt_outcome = catalog.find_table(cat, "rt")
  let rt_ok = match rt_outcome {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "virtual table",
    else => false
  }
  assert rt_ok, "unsupported virtual table module fails Unsupported naming the feature"
  let coll_outcome = catalog.find_table(cat, "coll")
  let coll_ok = match coll_outcome {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "custom collation",
    else => false
  }
  assert coll_ok, "custom collation fails Unsupported naming the feature"
  Ok(Stats(tables: 2, columns: 3, indexes: 0, rows: 1, views: 0, triggers: 0, disagreements: 0))
}

proc check_negative_control(dir: Path) -> Result[Bool] {
  let path = dir / "negative.db"
  let db = sqlite.open(path)?
  let _ = db.execute("CREATE TABLE t(a INTEGER)")?
  let _ = db.execute("INSERT INTO t VALUES (1), (2)")?
  db.close()
  let snapshot = source.open_quiescent(path)?
  let cat = catalog.load_catalog(snapshot, lim())?
  let stream_value = catalog.table_rows(cat, snapshot, "t", 10000000)?
  var actual: List[value.Value] = []
  for row in stream_value {
    actual += [row.values[0]]
  }
  assert compare_value_lists(actual, actual), "comparator accepts equal rows"
  var wrong_expectation: List[value.Value] = []
  for i in range(actual.len()) {
    if i == 0 {
      wrong_expectation += [value.SqlInt(99)]
    } else {
      wrong_expectation += [actual[i]]
    }
  }
  let expected_wrong = !compare_value_lists(wrong_expectation, actual)
  assert expected_wrong, "deliberately wrong expectation must be detected"
  Ok(true)
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  let max_payload = 10000000
  var stats = zero_stats()
  var generated_creates = 0
  var replay_statements = 0
  for page_size in [512, 4096, 65536] {
    let synthetic_path = dir / f"synthetic_{page_size}.db"
    build_synthetic(synthetic_path, page_size)?
    stats = add_stats(stats, verify_database(f"synthetic_{page_size}", synthetic_path, max_payload)?)
    let altered_path = dir / f"altered_{page_size}.db"
    build_altered(altered_path, page_size)?
    stats = add_stats(stats, verify_database(f"altered_{page_size}", altered_path, max_payload)?)
    for name in ["boxes", "laputa", "stats", "tinysentry"] {
      let replay_path = dir / f"{name}_{page_size}.db"
      let outcome = replay_database(name, replay_path, page_size)?
      replay_statements += outcome.statements
      stats = add_stats(stats, verify_database(f"{name}_{page_size}", replay_path, max_payload)?)
    }
    let generated_path = dir / f"generated_{page_size}.db"
    let table_count = 70
    let made = build_generated(generated_path, page_size, table_count, 12345 + page_size)?
    generated_creates += made
    stats = add_stats(stats, verify_database(f"generated_{page_size}", generated_path, max_payload)?)
  }
  let utf16 = check_utf16(dir)?
  let format = check_schema_format(dir)?
  let unsupported_stats = check_unsupported_objects(dir)?
  stats = add_stats(stats, unsupported_stats)
  let negative = check_negative_control(dir)?
  assert generated_creates >= 200, f"only {generated_creates} generated CREATE TABLE statements"
  assert stats.disagreements == 0, f"reference found {stats.disagreements} disagreements"
  print f"reference counts tables={stats.tables} columns={stats.columns} indexes={stats.indexes} rows={stats.rows} views={stats.views} triggers={stats.triggers} generated_creates={generated_creates} replay_statements={replay_statements} utf16_refused={utf16} schema_format_refused={format} negative_control={negative} disagreements={stats.disagreements}"
  print "reference ok"
}
