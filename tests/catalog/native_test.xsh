##! Native catalog tests using synthetic page images and the shared codecs.
use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.catalog.catalog
use src.rel.value.affinity
use src.storage.codec.header
use src.storage.codec.ordering
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.tree.source

type LeafEntry = {rowid: Int, values: List[value.Value]}
type IndexEntry = {values: List[value.Value]}

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 100, compound_terms: 100, columns: 100, parameters: 100, trigger_depth: 10, dirty_pages: 100, sort_rows: 100)
}

pure text(value_text: Str) -> value.Value {
  value.SqlText(bytes.from_text(value_text))
}

pure make_header(cookie: Int) -> header.DbHeader {
  header.DbHeader(
    page_size: 512,
    write_version: 1,
    read_version: 1,
    reserved_bytes: 0,
    usable_size: 512,
    max_embedded_payload: 64,
    min_embedded_payload: 32,
    leaf_payload_fraction: 32,
    change_counter: 1,
    page_count: 64,
    freelist_trunk: 0,
    freelist_pages: 0,
    schema_cookie: cookie,
    schema_format: 4,
    default_cache_size: 0,
    largest_root_page: 0,
    text_encoding: 1,
    user_version: 0,
    incremental_vacuum: 0,
    application_id: 0,
    version_valid_for: 1,
    sqlite_version: 3054001,
  )
}

pure schema_row(kind: Str, name: Str, tbl_name: Str, root: Int, sql_text: Str?) -> List[value.Value] {
  [text(kind), text(name), text(tbl_name), value.SqlInt(root), if sql_text == null { value.SqlNull } else { text(sql_text ?? "") }]
}

proc encode_record(values: List[value.Value]) -> Result[Bytes, failure.DbError] {
  record.encode(values)
}

proc encode_page(content: pagecodec.PageContent, page_number: Int, prefix: Bytes?) -> Result[Bytes, failure.DbError] {
  pagecodec.encode(content, page_number, 512, 512, prefix)
}

proc table_leaf(page_number: Int, entries: List[LeafEntry]) -> Result[Bytes, failure.DbError] {
  var cells: List[pagecodec.Cell] = []
  for entry in entries {
    let payload = encode_record(entry.values)?
    cells += [pagecodec.TableLeaf(pagecodec.TableLeafCell(rowid: entry.rowid, payload_size: payload.len(), local_payload: payload, overflow_page: null))]
  }
  encode_page(pagecodec.PageContent(kind: pagecodec.LeafTable, cells: cells, right_child: null), page_number, null)
}

proc index_leaf(page_number: Int, entries: List[IndexEntry]) -> Result[Bytes, failure.DbError] {
  var cells: List[pagecodec.Cell] = []
  for entry in entries {
    let payload = encode_record(entry.values)?
    cells += [pagecodec.IndexLeaf(pagecodec.IndexLeafCell(payload_size: payload.len(), local_payload: payload, overflow_page: null))]
  }
  encode_page(pagecodec.PageContent(kind: pagecodec.LeafIndex, cells: cells, right_child: null), page_number, null)
}

proc schema_page(rows: List[List[value.Value]], cookie: Int) -> Result[Bytes, failure.DbError] {
  var cells: List[pagecodec.Cell] = []
  var rowid = 1
  for row in rows {
    let payload = encode_record(row)?
    cells += [pagecodec.TableLeaf(pagecodec.TableLeafCell(rowid: rowid, payload_size: payload.len(), local_payload: payload, overflow_page: null))]
    rowid += 1
  }
  let raw_header = header.encode(make_header(cookie))?
  encode_page(pagecodec.PageContent(kind: pagecodec.LeafTable, cells: cells, right_child: null), 1, raw_header)
}

pure snapshot(overlay: Map[Bytes], page_count: Int) -> cpage.Snapshot {
  cpage.Snapshot(
    path: null,
    base: cpage.Generation(change_counter: 1, page_count: page_count, wal_salt: null, wal_frame: 0),
    format: cpage.PageFormat(page_size: 512, usable_size: 512),
    page_count: page_count,
    overlay: overlay,
    frames: {},
    wal_path: null,
  )
}

pure same_value(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right { value.SqlNull => true, else => false }
    value.SqlInt(a) => match right { value.SqlInt(b) => a == b, else => false }
    value.SqlReal(a) => match right { value.SqlReal(b) => a == b, else => false }
    value.SqlText(a) => match right { value.SqlText(b) => a == b, else => false }
    value.SqlBlob(a) => match right { value.SqlBlob(b) => a == b, else => false }
  }
}

proc base_overlay(rows: List[List[value.Value]], pages: List[List[LeafEntry]]) -> Result[Map[Bytes], failure.DbError] {
  var overlay: Map[Bytes] = {}
  overlay["1"] = schema_page(rows, 7)?
  var number = 2
  for entries in pages {
    overlay[f"{number}"] = table_leaf(number, entries)?
    number += 1
  }
  Ok(overlay)
}

proc expect_corrupt(result: Result[Unit, failure.DbError]) -> Bool {
  match result {
    Err(failure.DbError.Corrupt {..}) => true,
    else => false
  }
}

proc load_fails_corrupt(overlay: Map[Bytes], page_count: Int) -> Bool {
  let snap = snapshot(overlay, page_count)
  match catalog.load(snap, lim()) {
    Err(failure.DbError.Corrupt {..}) => true,
    else => false
  }
}

test catalog_resolves_rowid_tables_and_streams_typed_rows { |_|
  let rows: List[List[value.Value]] = [
    schema_row("table", "T", "T", 2, "CREATE TABLE T(a INTEGER PRIMARY KEY, b TEXT COLLATE NOCASE UNIQUE, c REAL DEFAULT 1.5, d BLOB, e REAL DEFAULT 3)"),
    schema_row("index", "sqlite_autoindex_T_1", "T", 3, null),
    schema_row("table", "sqlite_sequence", "sqlite_sequence", 4, "CREATE TABLE sqlite_sequence(name,seq)"),
  ]
  let table_rows: List[LeafEntry] = [
    LeafEntry(rowid: 10, values: [value.SqlNull, text("Ab"), value.SqlInt(3), value.SqlBlob(bytes.from_ints([1, 2])?), value.SqlNull]),
    LeafEntry(rowid: 11, values: [value.SqlNull, text("x")]),
  ]
  let sequence_rows: List[LeafEntry] = [LeafEntry(rowid: 1, values: [text("T"), value.SqlInt(11)])]
  var overlay = base_overlay(rows, [table_rows, [], sequence_rows])?
  overlay["3"] = index_leaf(3, [IndexEntry(values: [text("Ab"), value.SqlInt(10)]), IndexEntry(values: [text("x"), value.SqlInt(11)])])?
  let snap = snapshot(overlay, 5)
  let cat = catalog.load_catalog(snap, lim())?
  assert cat.schema.cookie == 7, "header cookie is kept"
  assert cat.schema.tables.len() == 2, "both tables load"
  let found = catalog.find_table(cat, "t")?
  assert found != null, "table names match ASCII case-insensitively"
  let t = found ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
  assert t.name == "T", "original table spelling is kept"
  assert t.rowid_alias == 0, "single INTEGER PRIMARY KEY aliases rowid"
  assert t.columns.len() == 5, "column count"
  assert t.columns[0].affinity == value.IntegerAffinity, "INTEGER affinity"
  assert t.columns[1].affinity == value.TextAffinity, "TEXT affinity"
  assert t.columns[1].collation == value.NoCase, "column collation resolves"
  assert t.columns[2].affinity == value.RealAffinity, "REAL affinity"
  assert t.columns[3].affinity == value.BlobAffinity, "BLOB affinity"
  assert t.columns[4].affinity == value.RealAffinity, "REAL affinity"
  assert t.columns[0].hidden == false, "ordinary columns are not hidden"
  assert t.indexes.len() == 1, "one automatic unique index"
  let ix = t.indexes[0]
  assert ix.name == "sqlite_autoindex_T_1" and ix.automatic and ix.unique and ix.root_page == 3, "automatic index resolves"
  assert ix.keys.len() == 1 and (ix.keys[0].column ?? -1) == 1 and ix.keys[0].collation == value.NoCase, "index key inherits column collation"
  assert ix.sql == null and ix.filter == null, "automatic index has no sql or filter"
  let stream_value = catalog.table_rows(cat, snap, "t", 1000)?
  var seen: List[schema.Row] = []
  for item in stream_value {
    seen += [item]
  }
  assert seen.len() == 2, "two rows stream"
  assert seen[0].rowid == 10, "rowid is present"
  assert seen[0].values.len() == 5, "row maps every column"
  assert same_value(seen[0].values[0], value.SqlInt(10)), "stored NULL alias reads as rowid"
  assert same_value(seen[0].values[1], text("Ab")), "text column"
  assert same_value(seen[0].values[2], value.SqlReal(3.0)), "integer stored in REAL column reads as real"
  assert same_value(seen[0].values[3], value.SqlBlob(bytes.from_ints([1, 2])?)), "blob column"
  assert same_value(seen[0].values[4], value.SqlNull), "present NULL stays NULL instead of using the default"
  assert same_value(seen[1].values[0], value.SqlInt(11)), "second alias"
  assert same_value(seen[1].values[2], value.SqlReal(1.5)), "short record gets REAL default"
  assert same_value(seen[1].values[3], value.SqlNull), "short record missing BLOB default is NULL"
  assert same_value(seen[1].values[4], value.SqlReal(3.0)), "short record gets integer default coerced to REAL"
  let seq = catalog.table_rows(cat, snap, "SQLITE_SEQUENCE", 1000)?
  var seq_values: List[schema.Row] = []
  for item in seq { seq_values += [item] }
  assert seq_values.len() == 1 and (seq_values[0].rowid ?? 0) == 1, "sqlite_sequence loads and reads"
  assert same_value(seq_values[0].values[0], text("T")), "sqlite_sequence row content"
}

test catalog_maps_without_rowid_storage_order_and_appended_keys { |_|
  let rows: List[List[value.Value]] = [
    schema_row("table", "w", "w", 2, "CREATE TABLE w(a TEXT, b INT, c TEXT, d BLOB, PRIMARY KEY(c DESC, a)) WITHOUT ROWID"),
    schema_row("index", "wi", "w", 3, "CREATE INDEX wi ON w(b)"),
  ]
  let snapshot_rows: List[IndexEntry] = [
    IndexEntry(values: [text("c3"), text("a3"), value.SqlInt(3), value.SqlBlob(bytes.from_ints([255])?)]),
    IndexEntry(values: [text("c2"), text("a1"), value.SqlInt(1), value.SqlBlob(bytes.from_ints([0])?)]),
    IndexEntry(values: [text("c1"), text("a2"), value.SqlInt(2), value.SqlNull]),
  ]
  var overlay = base_overlay(rows, [[]])?
  overlay["2"] = index_leaf(2, snapshot_rows)?
  overlay["3"] = index_leaf(3, [IndexEntry(values: [value.SqlInt(1), text("c2"), text("a1")]), IndexEntry(values: [value.SqlInt(2), text("c1"), text("a2")])])?
  let snap = snapshot(overlay, 4)
  let cat = catalog.load_catalog(snap, lim())?
  let w = catalog.find_table(cat, "w")?
  let table = w ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
  assert table.rowid_alias == null, "WITHOUT ROWID has no rowid alias"
  assert table.indexes.len() == 2, "synthetic primary key and explicit index"
  var primary: schema.Index? = null
  var explicit: schema.Index? = null
  for ix in table.indexes {
    if ix.automatic {
      primary = ix
    } else {
      explicit = ix
    }
  }
  let pk = primary ?? schema.Index(name: "", table: "", root_page: 0, unique: false, automatic: false, keys: [], filter: null, sql: null)
  assert pk.name == "sqlite_autoindex_w_1" and pk.root_page == 2 and pk.automatic, "synthetic primary key index"
  assert pk.keys.len() == 2 and (pk.keys[0].column ?? -1) == 2 and pk.keys[0].descending, "primary key order leads with c DESC"
  assert (pk.keys[1].column ?? -1) == 0 and !pk.keys[1].descending, "then a ascending"
  let whole = catalog.table_rows(cat, snap, "w", 1000)?
  var got: List[schema.Row] = []
  for item in whole { got += [item] }
  assert got.len() == 3, "all WITHOUT ROWID rows"
  assert got[0].rowid == null, "WITHOUT ROWID rows have no rowid"
  assert same_value(got[0].values[0], text("a3")) and same_value(got[0].values[1], value.SqlInt(3)) and same_value(got[0].values[2], text("c3")), "storage order maps back to declared order"
  assert same_value(got[2].values[3], value.SqlNull), "BLOB column in declared position"
  let ix = explicit ?? schema.Index(name: "", table: "", root_page: 0, unique: false, automatic: false, keys: [], filter: null, sql: null)
  let parts = catalog.index_key_parts(table, ix)?
  assert parts.len() == 3, "explicit index appends primary key columns"
  assert parts[0].collation == value.Binary and !parts[0].descending, "declared index key first"
  assert parts[1].descending and (pk.keys[0].column ?? -1) == 2, "appended primary key keeps DESC"
  assert !parts[2].descending, "appended primary key keeps ascending order"
}

test catalog_streams_lazily_and_stops_before_bad_pages { |_|
  let rows: List[List[value.Value]] = [
    schema_row("table", "t", "t", 2, "CREATE TABLE t(a INT)"),
  ]
  var overlay = base_overlay(rows, [])?
  let leaf = table_leaf(3, [LeafEntry(rowid: 5, values: [value.SqlInt(9)])])?
  overlay["3"] = leaf
  let interior = encode_page(pagecodec.PageContent(kind: pagecodec.InteriorTable, cells: [pagecodec.TableInterior(pagecodec.TableInteriorCell(left_child: 3, key: 10))], right_child: 99), 2, null)?
  overlay["2"] = interior
  let snap = snapshot(overlay, 4)
  let cat = catalog.load_catalog(snap, lim())?
  let stream_value = catalog.table_rows(cat, snap, "t", 1000)?
  var first: List[schema.Row] = []
  for item in stream_value {
    first += [item]
    break
  }
  assert first.len() == 1 and (first[0].rowid ?? 0) == 5, "first row is pulled before the bad child"
  let full = catalog.table_rows(cat, snap, "t", 1000)?
  var failed = false
  let outcome = try {
    for _ in full {}
    Ok(())
  }
  match outcome {
    Ok(_) => {},
    Err(failure.DbError.Corrupt {page, ..}) => if page == 99 { failed = true }
    Err(_) => {}
  }
  assert failed, "a full scan reaches the out of range child and fails Corrupt"
}

test catalog_reports_unsupported_objects_without_blocking_other_tables { |_|
  let rows: List[List[value.Value]] = [
    schema_row("table", "keep", "keep", 2, "CREATE TABLE keep(x INT)"),
    schema_row("table", "gen", "gen", 3, "CREATE TABLE gen(a INT, b INT GENERATED ALWAYS AS (a+1))"),
    schema_row("table", "coll", "coll", 4, "CREATE TABLE coll(x TEXT COLLATE CUSTOM)"),
    schema_row("table", "virt", "virt", 0, "CREATE VIRTUAL TABLE virt USING rtree(id, minx, maxx, miny, maxy)"),
    schema_row("table", "ft", "ft", 0, "CREATE VIRTUAL TABLE ft USING fts5(a, b UNINDEXED)"),
  ]
  let pages: List[List[LeafEntry]> = [
    [LeafEntry(rowid: 1, values: [value.SqlInt(7)])],
    [LeafEntry(rowid: 1, values: [value.SqlInt(1), value.SqlInt(2)])],
    [LeafEntry(rowid: 1, values: [text("x")])],
  ]
  let overlay = base_overlay(rows, pages)?
  let snap = snapshot(overlay, 5)
  let cat = catalog.load_catalog(snap, lim())?
  assert cat.schema.tables.len() == 2, "only supported tables are in the shared schema"
  let keep_rows = catalog.table_rows(cat, snap, "KEEP", 1000)?
  var values: List[schema.Row] = []
  for item in keep_rows { values += [item] }
  assert values.len() == 1 and same_value(values[0].values[0], value.SqlInt(7)), "other tables remain readable"
  let gen_outcome = catalog.find_table(cat, "gen")
  let gen_ok = match gen_outcome {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "generated column",
    else => false
  }
  assert gen_ok, "generated column fails Unsupported naming the feature"
  let coll_outcome = catalog.find_table(cat, "coll")
  let coll_ok = match coll_outcome {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "custom collation",
    else => false
  }
  assert coll_ok, "custom collation fails Unsupported naming the feature"
  let virt_outcome = catalog.find_table(cat, "virt")
  let virt_ok = match virt_outcome {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "virtual table",
    else => false
  }
  assert virt_ok, "unsupported virtual table module fails Unsupported naming the feature"
  let ft_found = catalog.find_table(cat, "ft")?
  assert ft_found != null, "fts5 virtual table loads as a supported table"
  let ft_table = ft_found ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
  assert ft_table.root_page == 0 and ft_table.columns.len() == 2, "fts5 columns resolve"
  assert ft_table.columns[0].definition.name == "a" and ft_table.columns[1].definition.name == "b", "fts5 column names resolve"
}

test catalog_rejects_malformed_and_inconsistent_schemas { |_|
  let base_rows: List[List[value.Value]] = [
    schema_row("table", "t", "t", 2, "CREATE TABLE t(a INT UNIQUE)"),
    schema_row("index", "sqlite_autoindex_t_1", "t", 3, null),
  ]
  let empty_table: List[LeafEntry] = []
  var ok_overlay = base_overlay(base_rows, [empty_table, empty_table])?
  ok_overlay["3"] = index_leaf(3, [])?
  assert !load_fails_corrupt(ok_overlay, 4), "valid fixture loads"
  var bad_row_overlay = base_overlay(base_rows, [empty_table, empty_table])?
  let short_payload = encode_record([text("table"), text("t"), text("t"), value.SqlInt(2)])?
  let short_cells: List[pagecodec.Cell] = [pagecodec.TableLeaf(pagecodec.TableLeafCell(rowid: 1, payload_size: short_payload.len(), local_payload: short_payload, overflow_page: null))]
  bad_row_overlay["1"] = encode_page(pagecodec.PageContent(kind: pagecodec.LeafTable, cells: short_cells, right_child: null), 1, header.encode(make_header(7))?)?
  assert load_fails_corrupt(bad_row_overlay, 4), "short schema row is Corrupt"
  let bad_sql_rows = [schema_row("table", "t", "t", 2, "CREATE TABLE t(a,,)")]
  var bad_sql_overlay = base_overlay(bad_sql_rows, [empty_table])?
  assert load_fails_corrupt(bad_sql_overlay, 4), "unparseable schema sql is Corrupt"
  let out_of_range_rows = [schema_row("table", "t", "t", 9, "CREATE TABLE t(a)")]
  var out_of_range_overlay = base_overlay(out_of_range_rows, [])?
  assert load_fails_corrupt(out_of_range_overlay, 4), "root page over page_count is Corrupt"
  let page_one_rows = [schema_row("table", "t", "t", 1, "CREATE TABLE t(a)")]
  var page_one_overlay = base_overlay(page_one_rows, [])?
  assert load_fails_corrupt(page_one_overlay, 4), "root page 1 is Corrupt"
  let shared_rows = [
    schema_row("table", "t", "t", 2, "CREATE TABLE t(a)"),
    schema_row("table", "u", "u", 2, "CREATE TABLE u(x)"),
  ]
  let shared_overlay = base_overlay(shared_rows, [empty_table])?
  assert load_fails_corrupt(shared_overlay, 4), "two tables sharing a root are Corrupt"
  let missing_rows = [
    schema_row("table", "t", "t", 2, "CREATE TABLE t(a)"),
    schema_row("index", "i", "missing", 3, "CREATE INDEX i ON missing(a)"),
  ]
  var missing_overlay = base_overlay(missing_rows, [empty_table])?
  missing_overlay["3"] = index_leaf(3, [])?
  assert load_fails_corrupt(missing_overlay, 4), "index with missing table is Corrupt"
  let wrong_auto_rows = [
    schema_row("table", "t", "t", 2, "CREATE TABLE t(a UNIQUE)"),
    schema_row("index", "sqlite_autoindex_t_9", "t", 3, null),
  ]
  var wrong_auto_overlay = base_overlay(wrong_auto_rows, [empty_table])?
  wrong_auto_overlay["3"] = index_leaf(3, [])?
  assert load_fails_corrupt(wrong_auto_overlay, 4), "wrong automatic index name is Corrupt"
  let missing_auto_rows = [schema_row("table", "t", "t", 2, "CREATE TABLE t(a UNIQUE)")]
  let missing_auto_overlay = base_overlay(missing_auto_rows, [empty_table])?
  assert load_fails_corrupt(missing_auto_overlay, 4), "missing automatic index is Corrupt"
  var wrong_root_kind_overlay = base_overlay(base_rows, [empty_table, empty_table])?
  wrong_root_kind_overlay["3"] = table_leaf(3, [])?
  assert load_fails_corrupt(wrong_root_kind_overlay, 4), "automatic index root with table page kind is Corrupt"
  let null_sql_overlay = base_overlay([schema_row("table", "t", "t", 2, null)], [empty_table])?
  assert load_fails_corrupt(null_sql_overlay, 4), "table row with null sql is Corrupt"
  let bad_view_overlay = base_overlay([schema_row("view", "v", "v", 2, "CREATE VIEW v AS SELECT 1")], [empty_table])?
  assert load_fails_corrupt(bad_view_overlay, 4), "view with a root page is Corrupt"
  let unknown_type_overlay = base_overlay([schema_row("nonsense", "x", "x", 2, "CREATE TABLE x(a)")], [empty_table])?
  assert load_fails_corrupt(unknown_type_overlay, 4), "unknown schema row type is Corrupt"
  let duplicate_columns_overlay = base_overlay([schema_row("table", "t", "t", 2, "CREATE TABLE t(a, A)")], [empty_table])?
  assert load_fails_corrupt(duplicate_columns_overlay, 4), "duplicate column names are Corrupt"
}

test catalog_refuses_utf16_and_unknown_schema_format { |_|
  let rows: List[List[value.Value]] = [schema_row("table", "t", "t", 2, "CREATE TABLE t(a)")]
  let overlay = base_overlay(rows, [[]])?
  let original = overlay["1"] ?? bytes.zero(0)?
  var utf16_page = bytes.concat([original[..56], bytes.from_ints([0, 0, 0, 2])?, original[60..]])
  var utf16_overlay = overlay
  utf16_overlay["1"] = utf16_page
  let utf16_snap = snapshot(utf16_overlay, 3)
  let utf16_refused = match catalog.load(utf16_snap, lim()) {
    Err(failure.DbError.Unsupported {feature, message}) => feature == "text encoding" and message.find("UTF-16") != null,
    else => false
  }
  assert utf16_refused, "UTF-16 database is refused by name"
  var format_page = bytes.concat([original[..44], bytes.from_ints([0, 0, 0, 5])?, original[48..]])
  var format_overlay = overlay
  format_overlay["1"] = format_page
  let format_snap = snapshot(format_overlay, 3)
  let format_refused = match catalog.load(format_snap, lim()) {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "schema format",
    else => false
  }
  assert format_refused, "unknown schema format is refused by name"
}

test catalog_matches_quoted_type_and_token_order_rules { |_|
  let rows: List[List[value.Value]] = [
    schema_row("table", "q", "q", 2, "CREATE TABLE q(x \"INTEGER\" PRIMARY KEY, y text, z \"double\" \"precision\")"),
    schema_row("table", "o1", "o1", 3, "CREATE TABLE o1(x TEXT UNIQUE PRIMARY KEY DESC)"),
    schema_row("index", "sqlite_autoindex_o1_1", "o1", 5, null),
    schema_row("table", "o2", "o2", 4, "CREATE TABLE o2(x TEXT PRIMARY KEY DESC UNIQUE)"),
    schema_row("index", "sqlite_autoindex_o2_1", "o2", 6, null),
  ]
  let pages: List[List[LeafEntry]> = [[], [], []]
  var overlay = base_overlay(rows, pages)?
  overlay["5"] = index_leaf(5, [])?
  overlay["6"] = index_leaf(6, [])?
  let snap = snapshot(overlay, 7)
  let cat = catalog.load_catalog(snap, lim())?
  let q = catalog.find_table(cat, "q")?
  let qt = q ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
  assert qt.rowid_alias == 0, "quoted INTEGER PRIMARY KEY aliases rowid"
  assert (qt.columns[0].definition.declared_type ?? "") == "INTEGER", "quoted INTEGER type normalizes"
  assert (qt.columns[1].definition.declared_type ?? "") == "TEXT", "lowercase text normalizes to SQLite spelling"
  let o1 = catalog.find_table(cat, "o1")?
  let o1t = o1 ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
  assert o1t.indexes.len() == 1 and !o1t.indexes[0].keys[0].descending, "UNIQUE before PRIMARY KEY DESC keeps ascending order"
  let o2 = catalog.find_table(cat, "o2")?
  let o2t = o2 ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
  assert o2t.indexes.len() == 1 and o2t.indexes[0].keys[0].descending, "PRIMARY KEY DESC before UNIQUE keeps descending order"
}

test catalog_names_fold_ascii_only_and_delay_without_rowid_integer_pk { |_|
  let rows: List[List[value.Value]] = [
    schema_row("table", "Ä", "Ä", 2, "CREATE TABLE \"Ä\"(a INT)"),
    schema_row("table", "ä", "ä", 3, "CREATE TABLE \"ä\"(a INT)"),
    schema_row("table", "d", "d", 4, "CREATE TABLE d(c0 INTEGER NOT NULL, c1 INT UNIQUE, PRIMARY KEY(c0), UNIQUE(c1, c0), UNIQUE(c0)) WITHOUT ROWID"),
    schema_row("index", "sqlite_autoindex_d_1", "d", 5, null),
    schema_row("index", "sqlite_autoindex_d_2", "d", 6, null),
  ]
  var overlay = base_overlay(rows, [[], [], [], [], []])?
  overlay["4"] = index_leaf(4, [])?
  overlay["5"] = index_leaf(5, [])?
  overlay["6"] = index_leaf(6, [])?
  let snap = snapshot(overlay, 7)
  let cat = catalog.load_catalog(snap, lim())?
  assert cat.schema.tables.len() == 3, "non-ASCII names remain distinct while ASCII case folds"
  let upper = catalog.find_table(cat, "Ä")?
  let lower = catalog.find_table(cat, "ä")?
  assert upper != null and lower != null, "both non-ASCII names are found"
  let d = catalog.find_table(cat, "D")?
  let dt = d ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
  assert dt.indexes.len() == 3, "delayed primary key produces three automatic indexes"
  var found_pk = false
  for ix in dt.indexes {
    if ix.name == "sqlite_autoindex_d_3" {
      found_pk = ix.automatic and ix.root_page == 4 and (ix.keys[0].column ?? -1) == 0
    }
  }
  assert found_pk, "INTEGER primary key on WITHOUT ROWID is numbered last and shares the table root"
}
