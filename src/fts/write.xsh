##! FTS5 shadow-table writer: CREATE VIRTUAL TABLE, inserts, updates, deletes, rebuild, optimize and integrity-check over snapshots.
# Format and semantics follow SQLite 3.54.1 ext/fts5/fts5_main.c, fts5_index.c, fts5_storage.c and fts5_config.c (public domain).

use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.fts.format
use src.fts.read
use src.fts.tokenizer
use src.rel.value.number
use src.sql.parser
use src.sql.token
use src.storage.codec.header
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.codec.varint
use src.storage.space
use src.storage.tree.index as index_tree
use src.storage.tree.index_write
use src.storage.tree.source
use src.storage.tree.table as table_tree
use src.storage.tree.table_write
use src.storage.tree.types as tree

const FTS5_VERSION = 4
const SEGID = 1
const LEAF_STRIDE = 137438953472
const POSITION_STRIDE = 4294967296
const MAX_TOKEN_BYTES = 32768
const DEFAULT_PGSZ = 4096
const MIN_PGSZ = 32
const MAX_PGSZ = 65536
const MAX_ROWID = 9223372036854775807

## The shadow table root pages of one FTS5 table.
export type Roots = {data: Int, idx: Int, content: Int, docsize: Int, config: Int}

## One opened FTS5 table: its stored name, configured columns and tokenizer, shadow roots and leaf page size.
export type Table = {name: Str, columns: List[read.Column], tokenizer: tokenizer.Tokenizer, roots: Roots, pgsz: Int}

## One row stored in the %_content shadow table.
export type ContentRow = {rowid: Int, values: List[value.Value]}

## One row to insert: a null rowid asks for automatic rowid allocation.
export type RowInput = {rowid: Int?, values: List[value.Value]}

## The result of an insert batch: the next snapshot, inserted row count and last allocated or explicit rowid.
export type WriteResult = {snapshot: cpage.Snapshot, changes: Int, last_rowid: Int?}

type SchemaEntry = {rowid: Int, kind: Str, name: Str, tbl_name: Str, root: Int, sql: Str?}

type VirtualTable = {name: Str, args: List[Str]}

type RawRow = {rowid: Int, values: List[value.Value]}

type PostingBuild = {rowid: Int, poslist: Bytes}

type TermBuild = {key: Str, term: Bytes, postings: List[PostingBuild]}

type LeafPage = {pgno: Int, data: Bytes}

type IdxRow = {term: Bytes, pgno: Int}

type DocsizeRow = {rowid: Int, blob: Bytes}

type BuiltIndex = {
  averages: Bytes,
  docsize: List[DocsizeRow],
  terms: List[TermBuild],
  leaves: List[LeafPage],
  idx_rows: List[IdxRow],
  row_count: Int,
  column_totals: List[Int],
}

type LeafOutput = {leaves: List[LeafPage], idx_rows: List[IdxRow]}

type SegmentWriter = {
  pgno: Int,
  buf: List[Int],
  pgidx: List[Int],
  prev_pgidx: Int,
  prev_term: Bytes,
  first_term: Bool,
  first_rowid: Bool,
  split_key: Bytes,
  leaves: List[LeafPage],
  idx_rows: List[IdxRow],
}

type ConfigRow = {key: Str, value: value.Value}

pure corrupt(message: Str) -> failure.DbError {
  failure.DbError.Corrupt(page: 0, message: message)
}

pure schema_corrupt(message: Str) -> failure.DbError {
  failure.DbError.Corrupt(page: 1, message: message)
}

pure unsupported(feature: Str, message: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: feature, message: message)
}

pure sql_error(message: Str) -> failure.DbError {
  failure.DbError.Sql(message: message)
}

pure from_error(error: Error) -> failure.DbError {
  match error {
    failure.DbError.Sql {message} => failure.DbError.Sql(message: message),
    failure.DbError.Unsupported {feature, message} => failure.DbError.Unsupported(feature: feature, message: message),
    failure.DbError.Constraint {kind, message} => failure.DbError.Constraint(kind: kind, message: message),
    failure.DbError.Mismatch {message} => failure.DbError.Mismatch(message: message),
    failure.DbError.TooBig {message} => failure.DbError.TooBig(message: message),
    failure.DbError.Range {message} => failure.DbError.Range(message: message),
    failure.DbError.Misuse {message} => failure.DbError.Misuse(message: message),
    failure.DbError.Busy {message} => failure.DbError.Busy(message: message),
    failure.DbError.BusyRecovery {message} => failure.DbError.BusyRecovery(message: message),
    failure.DbError.BusySnapshot {message} => failure.DbError.BusySnapshot(message: message),
    failure.DbError.Locked {message} => failure.DbError.Locked(message: message),
    failure.DbError.ReadOnly {message} => failure.DbError.ReadOnly(message: message),
    failure.DbError.Interrupted {message} => failure.DbError.Interrupted(message: message),
    failure.DbError.SchemaChanged {message} => failure.DbError.SchemaChanged(message: message),
    failure.DbError.CantOpen {message} => failure.DbError.CantOpen(message: message),
    failure.DbError.NotADatabase {message} => failure.DbError.NotADatabase(message: message),
    failure.DbError.Corrupt {page, message} => failure.DbError.Corrupt(page: page, message: message),
    failure.DbError.Full {message} => failure.DbError.Full(message: message),
    failure.DbError.Io {operation, message} => failure.DbError.Io(operation: operation, message: message),
    failure.DbError.ResourceLimit {limit, message} => failure.DbError.ResourceLimit(limit: limit, message: message),
    else => failure.DbError.Misuse(message: "unclassified fts5 write error"),
  }
}

pure max_payload(limits: transaction.Limits) -> Int {
  limits.value_bytes + limits.sql_bytes + 4096
}

pure ascii_lower_byte(byte: Int) -> Int {
  if byte >= 65 and byte <= 90 { byte + 32 } else { byte }
}

pure ascii_lower(text: Str) -> Str {
  let data = bytes.from_text(text)
  var out: List[Int] = []
  var i = 0
  while i < data.len() {
    out += [ascii_lower_byte(data.byte_at(i) ?? 0)]
    i += 1
  }
  match bytes.from_ints(out) {
    Ok(bytes_out) => bytes_out.decode_lossy(),
    Err(_) => text,
  }
}

pure ascii_eq_ci(left: Str, right: Str) -> Bool {
  ascii_lower(left) == ascii_lower(right)
}

pure make_bytes(values: List[Int]) -> Result[Bytes, failure.DbError] {
  match bytes.from_ints(values) {
    Ok(data) => Ok(data),
    Err(error) => Err(failure.DbError.Misuse(message: error.message)),
  }
}

pure append_varint(out: List[Int], value: Int) -> List[Int] {
  let encoded = varint.encode(value)
  var next = out
  var i = 0
  while i < encoded.len() {
    next += [encoded.byte_at(i) ?? 0]
    i += 1
  }
  next
}

pure append_bytes(out: List[Int], data: Bytes) -> List[Int] {
  var next = out
  var i = 0
  while i < data.len() {
    next += [data.byte_at(i) ?? 0]
    i += 1
  }
  next
}

pure u16_be(data: Bytes, offset: Int) -> Int {
  let high = data.byte_at(offset) ?? 0
  let low = data.byte_at(offset + 1) ?? 0
  high * 256 + low
}

pure u16_put(out: List[Int], offset: Int, value: Int) -> List[Int] {
  var next = out
  next[offset] = value.word_shr(8).bit_and(255)
  next[offset + 1] = value.bit_and(255)
  next
}

pure bytes_common_prefix(left: Bytes, right: Bytes) -> Int {
  var n = left.len()
  if right.len() < n { n = right.len() }
  var i = 0
  while i < n and (left.byte_at(i) ?? 0) == (right.byte_at(i) ?? 0) {
    i += 1
  }
  i
}

pure bytes_compare_prefix(left: Bytes, right: Bytes) -> Int {
  let left_len = left.len()
  let right_len = right.len()
  var n = left_len
  if right_len < n { n = right_len }
  var i = 0
  while i < n {
    let a = left.byte_at(i) ?? 0
    let b = right.byte_at(i) ?? 0
    if a < b { return -1 }
    if a > b { return 1 }
    i += 1
  }
  if left_len < right_len { return -1 }
  if left_len > right_len { return 1 }
  0
}

pure schema_text(item: value.Value, field: Str) -> Result[Str, failure.DbError] {
  match item {
    value.SqlText(data) => match data.utf8() {
      Ok(text) => Ok(text),
      Err(_) => Err(schema_corrupt("malformed schema row: " + field + " is not valid UTF-8")),
    },
    else => Err(schema_corrupt("malformed schema row: " + field + " is not text")),
  }
}

pure schema_int(item: value.Value, field: Str) -> Result[Int, failure.DbError] {
  match item {
    value.SqlInt(number) => if number < 0 {
      Err(schema_corrupt("malformed schema row: negative " + field))
    } else {
      Ok(number)
    },
    else => Err(schema_corrupt("malformed schema row: " + field + " is not an integer")),
  }
}

pure schema_sql(item: value.Value) -> Result[Str?, failure.DbError] {
  match item {
    value.SqlNull => Ok(null),
    value.SqlText(data) => match data.utf8() {
      Ok(text) => Ok(text),
      Err(_) => Err(schema_corrupt("malformed schema row: sql is not valid UTF-8")),
    },
    else => Err(schema_corrupt("malformed schema row: sql is not text")),
  }
}

proc scan_schema(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[List[SchemaEntry], failure.DbError] {
  var rows: List[SchemaEntry] = []
  let outcome = try {
    for item in table_tree.scan(snapshot, 1, tree.Forward, null, max_payload(limits)) {
      let vals = match record.decode(item.record) {
        Ok(decoded) => decoded,
        Err(failure.DbError.Corrupt {message, ..}) => { return Err(schema_corrupt("malformed schema row: " + message)) },
        Err(error) => { return Err(error) },
      }
      if vals.len() != 5 {
        return Err(schema_corrupt(f"malformed schema row: expected 5 fields, found {vals.len()}"))
      }
      let kind = schema_text(vals[0], "type")?
      let name = schema_text(vals[1], "name")?
      let tbl_name = schema_text(vals[2], "tbl_name")?
      let root = schema_int(vals[3], "rootpage")?
      let sql = schema_sql(vals[4])?
      rows += [SchemaEntry(rowid: item.rowid, kind: kind, name: name, tbl_name: tbl_name, root: root, sql: sql)]
    }
    Ok(())
  }
  match outcome {
    Ok(_) => Ok(rows),
    Err(error) => Err(from_error(error)),
  }
}

proc scan_table(snapshot: cpage.Snapshot, root: Int, max_payload: Int) -> Result[List[RawRow], failure.DbError] {
  var rows: List[RawRow] = []
  let outcome = try {
    for item in table_tree.scan(snapshot, root, tree.Forward, null, max_payload) {
      let vals = record.decode(item.record)?
      rows += [RawRow(rowid: item.rowid, values: vals)]
    }
    Ok(())
  }
  match outcome {
    Ok(_) => Ok(rows),
    Err(error) => Err(from_error(error)),
  }
}

proc scan_index_values(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], max_payload: Int) -> Result[List[List[value.Value]], failure.DbError] {
  var rows: List[List[value.Value]] = []
  let outcome = try {
    for item in index_tree.scan(snapshot, root, keys, tree.Forward, max_payload) {
      rows += [item.values]
    }
    Ok(())
  }
  match outcome {
    Ok(_) => Ok(rows),
    Err(error) => Err(from_error(error)),
  }
}

pure blank_parsed() -> ast.Parsed {
  ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
}

proc find_virtual(entries: List[SchemaEntry], table_name: Str, limits: transaction.Limits) -> Result[VirtualTable, failure.DbError] {
  var found = false
  var found_entry = SchemaEntry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
  for entry in entries {
    if !found and entry.kind == "table" and ascii_eq_ci(entry.name, table_name) {
      found = true
      found_entry = entry
    }
  }
  if !found {
    return Err(sql_error("no such table: " + table_name))
  }
  let sql_opt = found_entry.sql
  if sql_opt == null {
    return Err(unsupported("fts5", "table " + found_entry.name + " is not an fts5 virtual table"))
  }
  let sql_text = sql_opt ?? ""
  let parsed = match parser.parse_next(sql_text, limits) {
    Err(failure.DbError.Sql {message}) => { return Err(schema_corrupt("malformed schema sql: " + message)) },
    Err(error) => { return Err(error) },
    Ok(maybe) => {
      if maybe == null {
        return Err(schema_corrupt("malformed schema row: empty sql"))
      }
      maybe ?? blank_parsed()
    },
  }
  match parser.parse_next(parsed.tail, limits) {
    Ok(rest) => if rest != null {
      return Err(schema_corrupt("malformed schema row: schema sql has more than one statement"))
    },
    Err(failure.DbError.Sql {message}) => { return Err(schema_corrupt("malformed schema sql: " + message)) },
    Err(error) => { return Err(error) },
  }
  match parsed.statement {
    ast.MakeVirtual(virtual) => {
      if !ascii_eq_ci(virtual.module_name, "fts5") {
        return Err(unsupported("fts5", "virtual table module " + virtual.module_name + " is not supported"))
      }
      Ok(VirtualTable(name: virtual.name.name, args: virtual.args))
    },
    else => Err(unsupported("fts5", "table " + found_entry.name + " is not an fts5 virtual table")),
  }
}

pure require_shadow(entries: List[SchemaEntry], shadow_name: Str) -> Result[Int, failure.DbError] {
  for entry in entries {
    if entry.kind == "table" and ascii_eq_ci(entry.name, shadow_name) and entry.root > 0 {
      return Ok(entry.root)
    }
  }
  Err(schema_corrupt("fts5 shadow table " + shadow_name + " is missing"))
}

pure config_int(item: value.Value) -> Int? {
  match item {
    value.SqlInt(number) => {
      let out: Int? = number
      out
    },
    value.SqlText(data) => {
      match data.decode_lossy().parse_int() {
        Ok(number) => {
          let out: Int? = number
          out
        },
        Err(_) => null,
      }
    },
    else => null,
  }
}

proc read_config(snapshot: cpage.Snapshot, root: Int, limits: transaction.Limits) -> Result[Int, failure.DbError] {
  let keys = [ordering.KeyPart(collation: value.Binary, descending: false)]
  let raw_rows = scan_index_values(snapshot, root, keys, max_payload(limits))?
  var rows: List[ConfigRow] = []
  for vals in raw_rows {
    if vals.len() != 2 {
      return Err(schema_corrupt("malformed fts5 config row"))
    }
    let key = match vals[0] {
      value.SqlText(data) => data.decode_lossy(),
      else => { return Err(schema_corrupt("malformed fts5 config key")) },
    }
    rows += [ConfigRow(key: key, value: vals[1])]
  }
  var version = -1
  var saw_version = false
  var pgsz = DEFAULT_PGSZ
  for row in rows {
    let lower = ascii_lower(row.key)
    if lower == "version" {
      let parsed = config_int(row.value)
      if parsed == null { return Err(schema_corrupt("malformed fts5 config version")) }
      version = parsed ?? -1
      saw_version = true
    } else if lower == "pgsz" {
      let parsed = config_int(row.value)
      if parsed == null { return Err(schema_corrupt("malformed fts5 config pgsz")) }
      let number = parsed ?? DEFAULT_PGSZ
      if number < MIN_PGSZ or number > MAX_PGSZ { return Err(schema_corrupt("malformed fts5 config pgsz")) }
      pgsz = number
    } else if lower == "hashsize" or lower == "automerge" or lower == "usermerge" or lower == "crisismerge" or lower == "deletemerge" {
      ()
    } else if lower == "rank" {
      return Err(unsupported("fts5-rank", "rank configuration is not supported"))
    } else if lower == "secure-delete" {
      let parsed = config_int(row.value)
      if parsed == null { return Err(schema_corrupt("malformed fts5 secure-delete setting")) }
      if (parsed ?? 0) != 0 {
        return Err(unsupported("fts5-secure-delete", "secure-delete is not supported"))
      }
    } else if lower == "insttoken" {
      let parsed = config_int(row.value)
      if parsed == null { return Err(schema_corrupt("malformed fts5 insttoken setting")) }
      if (parsed ?? 0) != 0 {
        return Err(unsupported("fts5-insttoken", "insttoken is not supported"))
      }
    } else {
      return Err(unsupported("fts5-config", "unknown fts5 config key " + row.key))
    }
  }
  if !saw_version {
    return Err(sql_error("invalid fts5 file format (found 0, expected 4 or 5) - run 'rebuild'"))
  }
  if version != FTS5_VERSION {
    if version == 5 {
      return Err(unsupported("fts5-secure-delete", "fts5 version 5 indexes are not supported"))
    }
    return Err(sql_error(f"invalid fts5 file format (found {version}, expected 4 or 5) - run 'rebuild'"))
  }
  Ok(pgsz)
}

## Opens an FTS5 virtual table's schema, configuration and shadow roots from a snapshot.
export proc open_table(snapshot: cpage.Snapshot, table_name: Str, limits: transaction.Limits) -> Result[Table, failure.DbError] {
  let entries = scan_schema(snapshot, limits)?
  let virtual = find_virtual(entries, table_name, limits)?
  let config = read.parse_table_config(virtual.args)?
  let roots = Roots(data: require_shadow(entries, virtual.name + "_data")?, idx: require_shadow(entries, virtual.name + "_idx")?, content: require_shadow(entries, virtual.name + "_content")?, docsize: require_shadow(entries, virtual.name + "_docsize")?, config: require_shadow(entries, virtual.name + "_config")?)
  let pgsz = read_config(snapshot, roots.config, limits)?
  Ok(Table(name: virtual.name, columns: config.columns, tokenizer: config.tokenizer, roots: roots, pgsz: pgsz))
}

pure sql_quote(name: Str) -> Str {
  "'" + name.replace("'", with: "''") + "'"
}

pure stored_virtual_sql(text: Str) -> Result[Str, failure.DbError] {
  let toks = token.tokenize(text)
  if toks.len() == 0 or !token.is_keyword(toks[0], "create") {
    return Err(failure.DbError.Misuse(message: "statement text does not start with CREATE"))
  }
  var p = 1
  var skips = 0
  while skips < 2 and p < toks.len() {
    let tok = toks[p]
    if token.is_keyword(tok, "temp") or token.is_keyword(tok, "temporary") {
      p += 1
      skips += 1
    } else {
      skips = 2
    }
  }
  if p >= toks.len() or !token.is_keyword(toks[p], "virtual") {
    return Err(failure.DbError.Misuse(message: "statement text does not name a CREATE VIRTUAL TABLE"))
  }
  p += 1
  if p >= toks.len() or !token.is_keyword(toks[p], "table") {
    return Err(failure.DbError.Misuse(message: "statement text does not name a CREATE VIRTUAL TABLE"))
  }
  p += 1
  if p + 2 < toks.len() and token.is_keyword(toks[p], "if") and token.is_keyword(toks[p + 1], "not") and token.is_keyword(toks[p + 2], "exists") {
    p += 3
  }
  if p + 2 < toks.len() and toks[p + 1].text == "." {
    p += 2
  }
  if p >= toks.len() {
    return Err(failure.DbError.Misuse(message: "statement text has no object name"))
  }
  let name_start = toks[p].start
  var last_end = name_start
  for tok in toks {
    match tok.kind {
      token.Eof => {},
      else => { last_end = tok.end },
    }
  }
  if last_end < name_start {
    return Err(failure.DbError.Misuse(message: "statement text ends before the object name"))
  }
  Ok("CREATE VIRTUAL TABLE " + text.byte_slice(offset: name_start, length: last_end - name_start))
}

proc append_schema_row(snapshot: cpage.Snapshot, rowid: Int, kind: Str, name: Str, tbl_name: Str, root: Int, sql_text: Str, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let encoded = record.encode([
    value.SqlText(bytes.from_text(kind)),
    value.SqlText(bytes.from_text(name)),
    value.SqlText(bytes.from_text(tbl_name)),
    value.SqlInt(root),
    value.SqlText(bytes.from_text(sql_text)),
  ])?
  table_write.insert(snapshot, 1, rowid, encoded, limits)
}

proc finish_header(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let image = source.read_page(snapshot, 1)?
  if image.len() < 100 {
    return Err(failure.DbError.Corrupt(page: 1, message: "truncated database header"))
  }
  var fields = header.decode(image[..100])?
  fields.schema_cookie = (fields.schema_cookie + 1) % 4294967296
  if fields.schema_format == 0 {
    fields.schema_format = 4
    fields.text_encoding = 1
  }
  let prefix = header.encode(fields)?
  let merged = bytes.concat([prefix, image[100..]])
  space.put_page(snapshot, 1, merged, limits)
}

pure int_value(value_in: value.Value) -> Result[Int, failure.DbError] {
  match value_in {
    value.SqlInt(number) => Ok(number),
    else => Err(schema_corrupt("malformed fts5 shadow record: expected an integer")),
  }
}

pure blob_value(value_in: value.Value) -> Result[Bytes, failure.DbError] {
  match value_in {
    value.SqlBlob(data) => Ok(data),
    value.SqlText(data) => Ok(data),
    else => Err(schema_corrupt("malformed fts5 shadow record: expected a blob")),
  }
}

pure is_temporary_create(text: Str) -> Bool {
  let toks = token.tokenize(text)
  if toks.len() > 1 {
    let second = toks[1]
    token.is_keyword(second, "temp") or token.is_keyword(second, "temporary")
  } else {
    false
  }
}

proc create(snapshot: cpage.Snapshot, stmt: ast.CreateVirtual, parsed_text: Str, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  if !ascii_eq_ci(stmt.module_name, "fts5") {
    return Err(sql_error("no such module: " + stmt.module_name))
  }
  if is_temporary_create(parsed_text) {
    return Err(unsupported("temporary table", "temporary tables are not supported"))
  }
  if stmt.name.schema != null {
    let schema_name = ascii_lower(stmt.name.schema ?? "")
    if schema_name != "main" {
      if schema_name == "temp" or schema_name == "temporary" {
        return Err(unsupported("temporary table", "temporary tables are not supported"))
      }
      return Err(sql_error("unknown database " + (stmt.name.schema ?? "")))
    }
  }
  let config = read.parse_table_config(stmt.args)?
  if stmt.name.name.lower().starts_with("sqlite_") {
    return Err(sql_error("object name reserved for internal use: " + stmt.name.name))
  }
  let writable = space.open(snapshot)?
  let entries = scan_schema(writable, limits)?
  let table_name = stmt.name.name
  for entry in entries {
    if ascii_eq_ci(entry.name, table_name) {
      let existing_kind = if entry.kind == "view" { "view" } else if entry.kind == "index" { "index" } else { "table" }
      if existing_kind == "index" {
        return Err(sql_error("there is already an index named " + table_name))
      }
      if stmt.if_not_exists {
        return Ok(snapshot)
      }
      return Err(sql_error(existing_kind + " " + table_name + " already exists"))
    }
  }
  let shadow_names: List[Str] = [table_name + "_data", table_name + "_idx", table_name + "_content", table_name + "_docsize", table_name + "_config"]
  for shadow_name in shadow_names {
    for entry in entries {
      if ascii_eq_ci(entry.name, shadow_name) {
        return Err(sql_error("table " + shadow_name + " already exists"))
      }
    }
  }
  var current = writable
  let data_alloc = table_write.create_root(current, limits)?
  current = data_alloc.snapshot
  let idx_alloc = index_write.create_root(current, limits)?
  current = idx_alloc.snapshot
  let content_alloc = table_write.create_root(current, limits)?
  current = content_alloc.snapshot
  let docsize_alloc = table_write.create_root(current, limits)?
  current = docsize_alloc.snapshot
  let config_alloc = index_write.create_root(current, limits)?
  current = config_alloc.snapshot
  let stored_sql = stored_virtual_sql(parsed_text)?
  var content_columns = "id INTEGER PRIMARY KEY"
  for i in range(config.columns.len()) {
    content_columns += f", c{i}"
  }
  let data_sql = "CREATE TABLE " + sql_quote(table_name + "_data") + "(id INTEGER PRIMARY KEY, block BLOB)"
  let idx_sql = "CREATE TABLE " + sql_quote(table_name + "_idx") + "(segid, term, pgno, PRIMARY KEY(segid, term)) WITHOUT ROWID"
  let content_sql = "CREATE TABLE " + sql_quote(table_name + "_content") + "(" + content_columns + ")"
  let docsize_sql = "CREATE TABLE " + sql_quote(table_name + "_docsize") + "(id INTEGER PRIMARY KEY, sz BLOB)"
  let config_sql = "CREATE TABLE " + sql_quote(table_name + "_config") + "(k PRIMARY KEY, v) WITHOUT ROWID"
  var schema_rowid = 1
  for entry in entries {
    if entry.rowid >= schema_rowid { schema_rowid = entry.rowid + 1 }
  }
  current = append_schema_row(current, schema_rowid, "table", table_name, table_name, 0, stored_sql, limits)?
  schema_rowid += 1
  current = append_schema_row(current, schema_rowid, "table", table_name + "_data", table_name + "_data", data_alloc.page, data_sql, limits)?
  schema_rowid += 1
  current = append_schema_row(current, schema_rowid, "table", table_name + "_idx", table_name + "_idx", idx_alloc.page, idx_sql, limits)?
  schema_rowid += 1
  current = append_schema_row(current, schema_rowid, "table", table_name + "_content", table_name + "_content", content_alloc.page, content_sql, limits)?
  schema_rowid += 1
  current = append_schema_row(current, schema_rowid, "table", table_name + "_docsize", table_name + "_docsize", docsize_alloc.page, docsize_sql, limits)?
  schema_rowid += 1
  current = append_schema_row(current, schema_rowid, "table", table_name + "_config", table_name + "_config", config_alloc.page, config_sql, limits)?
  let config_keys = [ordering.KeyPart(collation: value.Binary, descending: false)]
  current = index_write.insert(current, config_alloc.page, config_keys, [value.SqlText(bytes.from_text("version")), value.SqlInt(FTS5_VERSION)], limits)?
  let avg_encoded = record.encode([value.SqlNull, value.SqlBlob(b"")])?
  current = table_write.insert(current, data_alloc.page, 1, avg_encoded, limits)?
  let empty_structure = make_bytes([0, 0, 0, 0, 0, 0, 0])?
  let structure_encoded = record.encode([value.SqlNull, value.SqlBlob(empty_structure)])?
  current = table_write.insert(current, data_alloc.page, 10, structure_encoded, limits)?
  finish_header(current, limits)
}

## Creates an FTS5 virtual table and its shadow tables on a snapshot, returning the next snapshot.
export proc create_virtual(snapshot: cpage.Snapshot, stmt: ast.CreateVirtual, parsed_text: Str, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  create(snapshot, stmt, parsed_text, limits)
}

proc content_rows_for(table: Table, snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[List[ContentRow], failure.DbError] {
  let raw = scan_table(snapshot, table.roots.content, max_payload(limits))?
  let ncols = table.columns.len()
  var rows: List[ContentRow] = []
  for item in raw {
    if item.values.len() != ncols + 1 {
      return Err(failure.DbError.Corrupt(page: table.roots.content, message: "malformed fts5 content row"))
    }
    var vals: List[value.Value] = []
    var i = 1
    while i < item.values.len() {
      vals += [item.values[i]]
      i += 1
    }
    rows += [ContentRow(rowid: item.rowid, values: vals)]
  }
  Ok(rows)
}

## Reads all rows of an FTS5 table's %_content shadow table in rowid order.
export proc content_rows(snapshot: cpage.Snapshot, table_name: Str, limits: transaction.Limits) -> Result[List[ContentRow], failure.DbError] {
  let table = open_table(snapshot, table_name, limits)?
  content_rows_for(table, snapshot, limits)
}

pure value_text_bytes(item: value.Value) -> Bytes? {
  match item {
    value.SqlNull => null,
    value.SqlInt(number_value) => {
      let out: Bytes? = number.integer_text(number_value)
      out
    },
    value.SqlReal(number_value) => match number.real_to_text(number_value) {
      value.SqlText(data) => {
        let out: Bytes? = data
        out
      },
      else => null,
    },
    value.SqlText(data) => {
      let out: Bytes? = data
      out
    },
    value.SqlBlob(data) => {
      let out: Bytes? = data
      out
    },
  }
}

pure encode_positions(positions: List[Int]) -> Result[Bytes, failure.DbError] {
  var out: List[Int] = []
  var prev_col = 0
  var prev_off = 0
  var first = true
  for pos in positions {
    let col = pos / POSITION_STRIDE
    let off = pos - col * POSITION_STRIDE
    if col < prev_col {
      return Err(failure.DbError.Misuse(message: "fts5 positions are not ordered by column"))
    }
    if !first and col == prev_col {
      let delta = off - prev_off
      if delta <= 0 {
        return Err(failure.DbError.Misuse(message: "fts5 positions are not increasing"))
      }
      out = append_varint(out, delta + 2)
    } else if col != prev_col {
      out = append_varint(out, 1)
      out = append_varint(out, col)
      out = append_varint(out, off + 2)
    } else {
      out = append_varint(out, off + 2)
    }
    prev_col = col
    prev_off = off
    first = false
  }
  make_bytes(out)
}

pure varint_length_at(data: List[Int], pos: Int) -> Int {
  var i = pos
  var n = 0
  while i < data.len() and n < 9 {
    let byte = data[i]
    i += 1
    n += 1
    if byte < 128 { return n }
  }
  n
}

pure varint_chunk_length(data: List[Int], pos: Int, max_bytes: Int) -> Int {
  let first = varint_length_at(data, pos)
  var total = first
  if first < max_bytes {
    var running = true
    while running and pos + total < data.len() {
      let nxt = varint_length_at(data, pos + total)
      if total + nxt > max_bytes {
        running = false
      } else {
        total += nxt
      }
    }
  }
  total
}

pure flush_leaf(w_in: SegmentWriter) -> Result[SegmentWriter, failure.DbError] {
  var w = w_in
  let sz = w.buf.len()
  if sz > 65535 {
    return Err(failure.DbError.TooBig(message: "fts5 leaf page exceeds 65535 bytes"))
  }
  w.buf = u16_put(w.buf, 2, sz)
  var payload = w.buf
  if w.pgidx.len() > 0 {
    payload = payload + w.pgidx
  }
  let leaf_data = make_bytes(payload)?
  w.leaves += [LeafPage(pgno: w.pgno, data: leaf_data)]
  if w.pgidx.len() > 0 {
    w.idx_rows += [IdxRow(term: w.split_key, pgno: w.pgno * 2)]
  }
  w.pgno += 1
  w.buf = [0, 0, 0, 0]
  w.pgidx = []
  w.prev_pgidx = 0
  w.first_term = true
  w.first_rowid = true
  w.split_key = b""
  Ok(w)
}

pure append_term(w_in: SegmentWriter, term: Bytes, pgsz: Int) -> Result[SegmentWriter, failure.DbError] {
  var w = w_in
  if w.buf.len() + w.pgidx.len() + term.len() + 2 >= pgsz and w.buf.len() > 4 {
    w = flush_leaf(w)?
  }
  if w.first_term and w.buf.len() > 4 {
    w = flush_leaf(w)?
  }
  w.pgidx = append_varint(w.pgidx, w.buf.len() - w.prev_pgidx)
  w.prev_pgidx = w.buf.len()
  if w.first_term {
    if w.pgno != 1 {
      var key = term
      if w.prev_term.len() > 0 {
        let cp = bytes_common_prefix(w.prev_term, term)
        let n = 1 + cp
        if n < term.len() {
          key = term[..n]
        }
      }
      w.split_key = key
    }
    w.buf = append_varint(w.buf, term.len())
    w.buf = append_bytes(w.buf, term)
    w.first_term = false
    w.first_rowid = false
  } else {
    let cp = bytes_common_prefix(w.prev_term, term)
    w.buf = append_varint(w.buf, cp)
    w.buf = append_varint(w.buf, term.len() - cp)
    w.buf = append_bytes(w.buf, term[cp..])
  }
  w.prev_term = term
  Ok(w)
}

pure append_posting(w_in: SegmentWriter, rowid: Int, absolute: Bool, prev_rowid: Int, poslist: Bytes, pgsz: Int) -> Result[SegmentWriter, failure.DbError] {
  var w = w_in
  if w.buf.len() + w.pgidx.len() >= pgsz {
    w = flush_leaf(w)?
  }
  if w.first_rowid {
    let off = w.buf.len()
    w.buf = u16_put(w.buf, 0, off)
    w.first_rowid = false
    w.buf = append_varint(w.buf, rowid)
  } else if absolute {
    w.buf = append_varint(w.buf, rowid)
  } else {
    w.buf = append_varint(w.buf, rowid - prev_rowid)
  }
  let size_varint = varint.encode(poslist.len() * 2)
  var payload: List[Int] = []
  var i = 0
  while i < size_varint.len() {
    payload += [size_varint.byte_at(i) ?? 0]
    i += 1
  }
  payload = append_bytes(payload, poslist)
  if w.buf.len() + w.pgidx.len() + payload.len() <= pgsz {
    w.buf = w.buf + payload
  } else {
    var pos = 0
    let total = payload.len()
    while pos < total {
      let n_space = pgsz - w.buf.len() - w.pgidx.len()
      let chunk = varint_chunk_length(payload, pos, n_space)
      var chunk_bytes: List[Int] = []
      var k = 0
      while k < chunk {
        chunk_bytes += [payload[pos + k]]
        k += 1
      }
      w.buf = w.buf + chunk_bytes
      pos += chunk
      if w.buf.len() + w.pgidx.len() >= pgsz {
        w = flush_leaf(w)?
      }
    }
  }
  Ok(w)
}

pure build_segment(terms: List[TermBuild], pgsz: Int) -> Result[LeafOutput, failure.DbError] {
  var w = SegmentWriter(pgno: 1, buf: [0, 0, 0, 0], pgidx: [], prev_pgidx: 0, prev_term: b"", first_term: true, first_rowid: false, split_key: b"", leaves: [], idx_rows: [])
  for term in terms {
    w = append_term(w, term.term, pgsz)?
    var first = true
    var prev_rowid = 0
    for posting in term.postings {
      w = append_posting(w, posting.rowid, first, prev_rowid, posting.poslist, pgsz)?
      prev_rowid = posting.rowid
      first = false
    }
  }
  if w.buf.len() > 4 {
    w = flush_leaf(w)?
  }
  Ok(LeafOutput(leaves: w.leaves, idx_rows: w.idx_rows))
}

pure build_index_data(table: Table, rows: List[ContentRow]) -> Result[BuiltIndex, failure.DbError] {
  let ordered = rows |> sort-by .rowid
  let ncols = table.columns.len()
  var column_totals: List[Int] = []
  for i in range(ncols) {
    column_totals += [0]
  }
  var postings_by_term: Map[List[PostingBuild]] = {}
  var term_by_key: Map[Bytes] = {}
  var docsize_rows: List[DocsizeRow] = []
  for row in ordered {
    if row.values.len() != ncols {
      return Err(failure.DbError.Mismatch(message: f"fts5 row has {row.values.len()} values for {ncols} columns"))
    }
    var counts: List[Int] = []
    var positions_by_term: Map[List[Int]] = {}
    var col_index = 0
    while col_index < ncols {
      let column = table.columns[col_index]
      if column.unindexed {
        counts += [0]
      } else {
        let text_opt = value_text_bytes(row.values[col_index])
        var token_count = 0
        if text_opt != null {
          let text_bytes = text_opt ?? b""
          let tokens = tokenizer.tokenize(table.tokenizer, text_bytes)
          token_count = tokens.len()
          var tok_index = 0
          while tok_index < tokens.len() {
            let token = tokens[tok_index]
            var token_bytes = token.text
            if token_bytes.len() > MAX_TOKEN_BYTES {
              token_bytes = token_bytes[..MAX_TOKEN_BYTES]
            }
            let term = bytes.concat([b"0", token_bytes])
            let key = term.hex()
            if term_by_key.get(key) is Err(_) {
              term_by_key[key] = term
            }
            let encoded_pos = col_index * POSITION_STRIDE + tok_index
            let previous = match positions_by_term.get(key) {
              Ok(existing) => existing,
              Err(_) => [],
            }
            positions_by_term[key] = previous + [encoded_pos]
            tok_index += 1
          }
        }
        counts += [token_count]
      }
      col_index += 1
    }
    var next_totals: List[Int] = []
    for i in range(ncols) {
      next_totals += [column_totals[i] + counts[i]]
    }
    column_totals = next_totals
    var docsize_ints: List[Int] = []
    for count in counts {
      docsize_ints = append_varint(docsize_ints, count)
    }
    docsize_rows += [DocsizeRow(rowid: row.rowid, blob: make_bytes(docsize_ints)?)]
    for {key, value: positions} in positions_by_term {
      let encoded = encode_positions(positions)?
      let previous_postings = match postings_by_term.get(key) {
        Ok(existing) => existing,
        Err(_) => [],
      }
      postings_by_term[key] = previous_postings + [PostingBuild(rowid: row.rowid, poslist: encoded)]
    }
  }
  var terms: List[TermBuild] = []
  for {key, value: postings} in postings_by_term {
    let term = match term_by_key.get(key) {
      Ok(found) => found,
      Err(_) => b"",
    }
    terms += [TermBuild(key: key, term: term, postings: postings)]
  }
  let sorted_terms = terms |> sort-by .key
  let segment = build_segment(sorted_terms, table.pgsz)?
  var avg_ints: List[Int] = []
  avg_ints = append_varint(avg_ints, ordered.len())
  for total in column_totals {
    avg_ints = append_varint(avg_ints, total)
  }
  Ok(BuiltIndex(averages: make_bytes(avg_ints)?, docsize: docsize_rows, terms: sorted_terms, leaves: segment.leaves, idx_rows: segment.idx_rows, row_count: ordered.len(), column_totals: column_totals))
}

pure structure_record(leaf_count: Int) -> Result[Bytes, failure.DbError] {
  var out: List[Int] = [0, 0, 0, 0]
  if leaf_count == 0 {
    out += [0]
    out += [0]
    out += [0]
  } else {
    out = append_varint(out, 1)
    out = append_varint(out, 1)
    out = append_varint(out, 1)
    out = append_varint(out, 0)
    out = append_varint(out, 1)
    out = append_varint(out, SEGID)
    out = append_varint(out, 1)
    out = append_varint(out, leaf_count)
  }
  make_bytes(out)
}

proc rebuild_index(snapshot: cpage.Snapshot, table: Table, rows: List[ContentRow], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let built = build_index_data(table, rows)?
  var current = table_write.clear(snapshot, table.roots.data, limits)?
  current = index_write.clear(current, table.roots.idx, limits)?
  current = table_write.clear(current, table.roots.docsize, limits)?
  let averages_record = record.encode([value.SqlNull, value.SqlBlob(built.averages)])?
  current = table_write.insert(current, table.roots.data, 1, averages_record, limits)?
  let structure = structure_record(built.leaves.len())?
  let structure_encoded = record.encode([value.SqlNull, value.SqlBlob(structure)])?
  current = table_write.insert(current, table.roots.data, 10, structure_encoded, limits)?
  for leaf in built.leaves {
    let leaf_id = SEGID * LEAF_STRIDE + leaf.pgno
    let leaf_record = record.encode([value.SqlNull, value.SqlBlob(leaf.data)])?
    current = table_write.insert(current, table.roots.data, leaf_id, leaf_record, limits)?
  }
  let idx_keys = [ordering.KeyPart(collation: value.Binary, descending: false), ordering.KeyPart(collation: value.Binary, descending: false)]
  for item in built.idx_rows {
    let idx_values = [value.SqlInt(SEGID), value.SqlBlob(item.term), value.SqlInt(item.pgno)]
    current = index_write.insert(current, table.roots.idx, idx_keys, idx_values, limits)?
  }
  for doc in built.docsize {
    let doc_record = record.encode([value.SqlNull, value.SqlBlob(doc.blob)])?
    current = table_write.insert(current, table.roots.docsize, doc.rowid, doc_record, limits)?
  }
  Ok(current)
}

proc write_rows_for(table: Table, snapshot: cpage.Snapshot, rows: List[ContentRow], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let ncols = table.columns.len()
  var seen: Map[Bool] = {}
  for row in rows {
    if row.values.len() != ncols {
      return Err(sql_error(f"table {table.name} has {ncols} columns but {row.values.len()} values were supplied"))
    }
    let key = f"{row.rowid}"
    if seen.get(key) is Ok(_) {
      return Err(failure.DbError.Constraint(kind: failure.RowidConstraint, message: "constraint failed"))
    }
    seen[key] = true
  }
  let ordered = rows |> sort-by .rowid
  var current = table_write.clear(snapshot, table.roots.content, limits)?
  for row in ordered {
    var record_values: List[value.Value] = [value.SqlNull]
    for item in row.values {
      record_values += [item]
    }
    let encoded = record.encode(record_values)?
    current = table_write.insert(current, table.roots.content, row.rowid, encoded, limits)?
  }
  rebuild_index(current, table, ordered, limits)
}

## Replaces the stored rows of an FTS5 table with rows and rebuilds its shadow index.
export proc write_rows(snapshot: cpage.Snapshot, table_name: Str, rows: List[ContentRow], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let writable = space.open(snapshot)?
  let table = open_table(writable, table_name, limits)?
  write_rows_for(table, writable, rows, limits)
}

pure find_row_index(rows: List[ContentRow], rowid: Int) -> Int {
  var i = 0
  while i < rows.len() {
    if rows[i].rowid == rowid { return i }
    i += 1
  }
  -1
}

pure next_free_positive(rows: List[ContentRow], start: Int) -> Int {
  var candidate = start
  while candidate <= MAX_ROWID {
    if find_row_index(rows, candidate) < 0 { return candidate }
    candidate += 1
  }
  1
}

pure choose_rowid(rows: List[ContentRow], has_rows: Bool, max_rowid: Int) -> Int {
  if !has_rows { return 1 }
  if max_rowid < MAX_ROWID { return max_rowid + 1 }
  next_free_positive(rows, 1)
}

## Inserts rows with SQLite rowid conflict semantics and rebuilds the FTS5 index.
export proc insert_rows(snapshot: cpage.Snapshot, table_name: Str, inputs: List[RowInput], conflict: ast.Conflict, limits: transaction.Limits) -> Result[WriteResult, failure.DbError] {
  let writable = space.open(snapshot)?
  let table = open_table(writable, table_name, limits)?
  let existing = content_rows_for(table, writable, limits)?
  let ncols = table.columns.len()
  var working = existing
  var has_rows = working.len() > 0
  var max_rowid = if has_rows { working[working.len() - 1].rowid } else { 0 }
  var inserted = 0
  var last_rowid: Int? = null
  for input in inputs {
    if input.values.len() != ncols {
      return Err(sql_error(f"table {table.name} has {ncols} columns but {input.values.len()} values were supplied"))
    }
    let chosen = if input.rowid != null {
      input.rowid ?? 0
    } else {
      choose_rowid(working, has_rows, max_rowid)
    }
    let existing_index = find_row_index(working, chosen)
    if existing_index >= 0 {
      match conflict {
        ast.ConflictIgnore => { continue },
        ast.ConflictReplace => {
          working[existing_index] = ContentRow(rowid: chosen, values: input.values)
          inserted += 1
          let found: Int? = chosen
          last_rowid = found
        },
        else => { return Err(failure.DbError.Constraint(kind: failure.RowidConstraint, message: "constraint failed")) },
      }
    } else {
      working += [ContentRow(rowid: chosen, values: input.values)]
      inserted += 1
      let found: Int? = chosen
      last_rowid = found
      if !has_rows or chosen > max_rowid { max_rowid = chosen }
      has_rows = true
    }
  }
  let final_rows = working |> sort-by .rowid
  let next = write_rows_for(table, writable, final_rows, limits)?
  Ok(WriteResult(snapshot: next, changes: inserted, last_rowid: last_rowid))
}

proc rebuild_from_content(snapshot: cpage.Snapshot, table_name: Str, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let writable = space.open(snapshot)?
  let table = open_table(writable, table_name, limits)?
  let rows = content_rows_for(table, writable, limits)?
  rebuild_index(writable, table, rows, limits)
}

proc docsize_map(snapshot: cpage.Snapshot, table: Table, limits: transaction.Limits) -> Result[Map[List[Int]], failure.DbError] {
  let raw = scan_table(snapshot, table.roots.docsize, max_payload(limits))?
  var result: Map[List[Int]] = {}
  for item in raw {
    if item.values.len() != 2 {
      return Err(failure.DbError.Corrupt(page: table.roots.docsize, message: "malformed fts5 docsize row"))
    }
    let blob = blob_value(item.values[1])?
    let decoded = format.decode_docsize(blob, table.columns.len())?
    result[f"{item.rowid}"] = decoded
  }
  Ok(result)
}

proc check_idx_rows(snapshot: cpage.Snapshot, table: Table, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  let keys = [ordering.KeyPart(collation: value.Binary, descending: false), ordering.KeyPart(collation: value.Binary, descending: false)]
  let idx_rows = scan_index_values(snapshot, table.roots.idx, keys, max_payload(limits))?
  let data_rows = scan_table(snapshot, table.roots.data, max_payload(limits))?
  var leaves: Map[Bytes] = {}
  for item in data_rows {
    if item.values.len() == 2 {
      let block = blob_value(item.values[1])?
      leaves[f"{item.rowid}"] = block
    }
  }
  for vals in idx_rows {
    if vals.len() != 3 {
      return Err(failure.DbError.Corrupt(page: table.roots.idx, message: "malformed fts5 idx row"))
    }
    let segid = int_value(vals[0])?
    let term = blob_value(vals[1])?
    let pgno_encoded = int_value(vals[2])?
    if segid <= 0 or pgno_encoded < 2 {
      return Err(failure.DbError.Corrupt(page: table.roots.idx, message: "malformed fts5 idx entry"))
    }
    let leaf_pgno = pgno_encoded / 2
    let leaf_id = segid * LEAF_STRIDE + leaf_pgno
    let leaf = match leaves.get(f"{leaf_id}") {
      Ok(data) => data,
      Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: f"fts5 idx entry names missing leaf page {leaf_pgno}")) },
    }
    if leaf.len() < 4 {
      return Err(failure.DbError.Corrupt(page: 0, message: "fts5 leaf page is too short"))
    }
    let sz_leaf = u16_be(leaf, 2)
    if sz_leaf < 4 or sz_leaf > leaf.len() {
      return Err(failure.DbError.Corrupt(page: 0, message: "fts5 leaf page has an invalid logical size"))
    }
    if sz_leaf >= leaf.len() {
      return Err(failure.DbError.Corrupt(page: 0, message: "fts5 idx entry points at a termless leaf"))
    }
    let first_term_varint = varint.decode_at(leaf, sz_leaf)?
    let first_term_off = first_term_varint.value
    if first_term_off < 4 or first_term_off >= sz_leaf {
      return Err(failure.DbError.Corrupt(page: 0, message: "fts5 leaf page has an invalid first term offset"))
    }
    let term_len_varint = varint.decode_at(leaf, first_term_off)?
    let term_len = term_len_varint.value
    if term_len <= 0 or term_len_varint.next + term_len > sz_leaf {
      return Err(failure.DbError.Corrupt(page: 0, message: "fts5 leaf page has an invalid first term length"))
    }
    let first_term = leaf[term_len_varint.next..term_len_varint.next + term_len]
    if bytes_compare_prefix(first_term, term) < 0 {
      return Err(failure.DbError.Corrupt(page: 0, message: "fts5 idx split key is larger than the leaf's first term"))
    }
  }
  Ok(())
}

## Verifies that an FTS5 table's content, docsize, averages and inverted index agree.
export proc integrity_check(snapshot: cpage.Snapshot, table_name: Str, limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  let table = open_table(snapshot, table_name, limits)?
  let rows = content_rows_for(table, snapshot, limits)?
  let built = build_index_data(table, rows)?
  let stored_docsize = docsize_map(snapshot, table, limits)?
  let expected_docsize = decode_docsize_map(built.docsize, table.columns.len())?
  if stored_docsize.len() != expected_docsize.len() {
    return Err(failure.DbError.Corrupt(page: 0, message: "fts5 docsize row count does not match content"))
  }
  for doc in built.docsize {
    let key = f"{doc.rowid}"
    let stored = match stored_docsize.get(key) {
      Ok(blob) => blob,
      Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "fts5 docsize record is missing")) },
    }
    let expected = match expected_docsize.get(key) {
      Ok(decoded) => decoded,
      Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "fts5 docsize record is missing")) },
    }
    if stored != expected {
      return Err(failure.DbError.Corrupt(page: 0, message: "fts5 docsize does not match content"))
    }
  }
  let index = read.open(snapshot, table.name, limits)?
  if index.total_rows != built.row_count {
    return Err(failure.DbError.Corrupt(page: 0, message: "fts5 averages row count does not match content"))
  }
  if index.column_totals != built.column_totals {
    return Err(failure.DbError.Corrupt(page: 0, message: "fts5 averages column totals do not match content"))
  }
  if index.docsize.len() != expected_docsize.len() {
    return Err(failure.DbError.Corrupt(page: 0, message: "fts5 docsize leaves do not match content"))
  }
  for {key, value: expected} in expected_docsize {
    let actual = match index.docsize.get(key) {
      Ok(found) => found,
      Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "fts5 docsize leaves do not match content")) },
    }
    if actual != expected {
      return Err(failure.DbError.Corrupt(page: 0, message: "fts5 docsize leaves do not match content"))
    }
  }
  var actual_terms: Map[List[read.Posting]] = {}
  for entry in index.terms {
    actual_terms[entry.term.hex()] = entry.postings
  }
  if actual_terms.len() != built.terms.len() {
    return Err(failure.DbError.Corrupt(page: 0, message: "fts5 inverted index term set does not match content"))
  }
  for term in built.terms {
    let token = term.term[1..]
    let key = token.hex()
    let actual_postings = match actual_terms.get(key) {
      Ok(found) => found,
      Err(_) => { return Err(failure.DbError.Corrupt(page: 0, message: "fts5 inverted index term is missing")) },
    }
    if actual_postings.len() != term.postings.len() {
      return Err(failure.DbError.Corrupt(page: 0, message: "fts5 inverted index postings do not match content"))
    }
    var i = 0
    while i < term.postings.len() {
      let expected_posting = term.postings[i]
      let actual_posting = actual_postings[i]
      if expected_posting.rowid != actual_posting.rowid {
        return Err(failure.DbError.Corrupt(page: 0, message: "fts5 inverted index rowids do not match content"))
      }
      let decoded = format.decode_positions(expected_posting.poslist, table.columns.len())?
      if decoded != actual_posting.positions {
        return Err(failure.DbError.Corrupt(page: 0, message: "fts5 inverted index positions do not match content"))
      }
      i += 1
    }
  }
  check_idx_rows(snapshot, table, limits)?
  Ok(())
}

pure decode_docsize_map(rows: List[DocsizeRow], ncols: Int) -> Result[Map[List[Int]], failure.DbError] {
  var result: Map[List[Int]] = {}
  for doc in rows {
    result[f"{doc.rowid}"] = format.decode_docsize(doc.blob, ncols)?
  }
  Ok(result)
}

enum FtsCommand { CmdRebuild, CmdOptimize, CmdIntegrityCheck, CmdDeleteAll, CmdMerge, CmdFlush, CmdPrefixIndex, CmdUnknown }

pure classify_command(command_text: Str) -> FtsCommand {
  let lower = ascii_lower(command_text)
  if lower == "rebuild" {
    CmdRebuild
  } else if lower == "optimize" {
    CmdOptimize
  } else if lower == "integrity-check" {
    CmdIntegrityCheck
  } else if lower == "delete-all" {
    CmdDeleteAll
  } else if lower == "merge" {
    CmdMerge
  } else if lower == "flush" {
    CmdFlush
  } else if lower == "prefix-index" {
    CmdPrefixIndex
  } else {
    CmdUnknown
  }
}

## Applies an FTS5 special INSERT command such as rebuild, optimize or integrity-check.
export proc command(snapshot: cpage.Snapshot, table_name: Str, command_text: Str, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  match classify_command(command_text) {
    CmdRebuild => rebuild_from_content(snapshot, table_name, limits),
    CmdOptimize => rebuild_from_content(snapshot, table_name, limits),
    CmdIntegrityCheck => {
      integrity_check(snapshot, table_name, limits)?
      Ok(snapshot)
    },
    CmdDeleteAll => Err(sql_error("'delete-all' may only be used with a contentless or external content fts5 table")),
    CmdMerge => Err(unsupported("fts5-command", "fts5 command " + command_text + " is not supported")),
    CmdFlush => Err(unsupported("fts5-command", "fts5 command " + command_text + " is not supported")),
    CmdPrefixIndex => Err(unsupported("fts5-command", "fts5 command " + command_text + " is not supported")),
    CmdUnknown => Err(sql_error("unknown fts5 command: " + command_text)),
  }
}
