##! Native catalog over SQLite's schema table: resolves and validates schema objects and streams typed rows.

use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.rel.value.affinity
use src.sql.parser
use src.sql.token
use src.storage.codec.header
use src.storage.codec.ordering
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.tree.index
use src.storage.tree.source
use src.storage.tree.table
use src.storage.tree.types as tree

## An unsupported schema object that load skipped while recording why using it fails.
export type UnsupportedObject = {kind: Str, name: Str, table: Str, feature: Str, message: Str}

## The catalog result: resolved supported schema, skipped objects and automatic index origins.
export type Catalog = {schema: schema.Schema, unsupported: Map[UnsupportedObject], origins: Map[Str]}

type RawRow = {rowid: Int, kind: Str, name: Str, tbl_name: Str, root: Int, sql: Str?}
type KeySpec = {column: Int?, expr: ast.Expr, collation: value.Collation, descending: Bool}
type KeyCandidate = {keys: List[KeySpec], origin: Str, column_level: Bool}
type AutoSpec = {name: Str, keys: List[KeySpec], synthetic: Bool, origin: Str}
type TableBuild = {name: Str, row: RawRow, table: schema.Table, body: ast.TableBody, autos: List[AutoSpec], explicit: List[schema.Index]}
enum TableOutcome { TableSupported(TableBuild), TableUnsupported(UnsupportedObject) }
type FtsGobble = {word: Str, next: Int}

pure corrupt(page: Int, message: Str) -> failure.DbError {
  failure.DbError.Corrupt(page: page, message: message)
}

pure to_db_error(error: Error) -> failure.DbError {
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
    else => failure.DbError.Misuse(message: "unclassified catalog error")
  }
}

pure ascii_lower(text: Str) -> Str {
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
    Ok(data) => data.decode_lossy()
    Err(_) => text
  }
}

pure ascii_equal(left: Str, right: Str) -> Bool {
  ascii_lower(left) == ascii_lower(right)
}

pure decode_schema_text(data: Bytes, what: Str) -> Result[Str, failure.DbError] {
  match data.utf8() {
    Ok(text) => Ok(text)
    Err(_) => Err(corrupt(1, f"malformed schema row: {what} is not valid UTF-8"))
  }
}

pure dequote_single(raw: Str) -> Str {
  let n = raw.byte_len()
  if n < 2 {
    return raw
  }
  let first = raw.byte_at(0) ?? 0
  let last = raw.byte_at(n - 1) ?? 0
  var open = 0
  var close = 0
  var doubled = false
  if first == 34 and last == 34 {
    open = 34
    close = 34
    doubled = true
  } else if first == 96 and last == 96 {
    open = 96
    close = 96
    doubled = true
  } else if first == 91 and last == 93 {
    open = 91
    close = 93
  } else {
    return raw
  }
  var i = 1
  let limit = n - 1
  var out: List[Int] = []
  var clean = true
  while i < limit {
    let b = raw.byte_at(i) ?? 0
    if b == close {
      if doubled and i + 1 < limit and (raw.byte_at(i + 1) ?? 0) == open {
        out += [close]
        i += 2
      } else {
        clean = false
        i += 1
      }
    } else {
      out += [b]
      i += 1
    }
  }
  if !clean {
    return raw
  }
  match bytes.from_ints(out) {
    Ok(data) => data.decode_lossy()
    Err(_) => raw
  }
}

pure canonical_declared_type(text: Str) -> Str {
  let lower = ascii_lower(text)
  if lower == "int" {
    "INT"
  } else if lower == "integer" {
    "INTEGER"
  } else if lower == "text" {
    "TEXT"
  } else if lower == "blob" {
    "BLOB"
  } else if lower == "real" {
    "REAL"
  } else {
    text
  }
}

pure normalize_declared_type(raw: Str?) -> Str? {
  if raw == null {
    null
  } else {
    let given = raw ?? ""
    let dequoted = dequote_single(given)
    canonical_declared_type(dequoted)
  }
}

pure collation_from_name(name: Str) -> Result[value.Collation, failure.DbError] {
  let lower = ascii_lower(name)
  if lower == "binary" {
    Ok(value.Binary)
  } else if lower == "nocase" {
    Ok(value.NoCase)
  } else if lower == "rtrim" {
    Ok(value.RTrim)
  } else {
    Err(failure.DbError.Unsupported(feature: "custom collation", message: f"collation {name} is not supported"))
  }
}

pure column_position(columns: List[schema.Column], name: Str) -> Int? {
  let key = ascii_lower(name)
  var found: Int? = null
  var i = 0
  while i < columns.len() and found == null {
    let col = columns[i]
    if ascii_lower(col.definition.name) == key {
      found = i
    }
    i += 1
  }
  found
}

pure column_expr(name: Str) -> ast.Expr {
  ast.Column(ast.ColumnRef(schema: null, table: null, name: name, double_quoted: false))
}

pure empty_parsed() -> ast.Parsed {
  ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
}

pure parse_schema_sql(sql_text: Str, limits: transaction.Limits) -> Result[ast.Parsed, failure.DbError] {
  match parser.parse_next(sql_text, limits) {
    Ok(maybe) => {
      if maybe == null {
        return Err(corrupt(1, "malformed schema row: empty sql"))
      }
      let parsed = maybe ?? empty_parsed()
      match parser.parse_next(parsed.tail, limits) {
        Ok(rest) => if rest == null {
          Ok(parsed)
        } else {
          Err(corrupt(1, "malformed schema row: schema sql has more than one statement"))
        },
        Err(failure.DbError.Sql {message}) => Err(corrupt(1, "malformed schema sql: " + message)),
        Err(error) => Err(error)
      }
    },
    Err(failure.DbError.Sql {message}) => Err(corrupt(1, "malformed schema sql: " + message)),
    Err(error) => Err(error)
  }
}

proc read_cookie(snapshot: cpage.Snapshot) -> Result[Int, failure.DbError] {
  if snapshot.page_count == 0 {
    return Ok(0)
  }
  let image = source.read_page(snapshot, 1)?
  let prefix = if image.len() >= 100 { image[..100] } else { image }
  let decoded = header.decode(prefix)?
  Ok(decoded.schema_cookie)
}

proc read_schema_rows(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[List[RawRow]] {
  if snapshot.page_count == 0 {
    return Ok([])
  }
  let max_payload = limits.sql_bytes + limits.value_bytes + 4096
  var rows: List[RawRow] = []
  for item in table.scan(snapshot, 1, tree.Forward, null, max_payload) {
    let vals = match record.decode(item.record) {
      Ok(decoded) => decoded,
      Err(failure.DbError.Corrupt {message, ..}) => { return Err(corrupt(1, "malformed schema row: " + message)) },
      Err(error) => { return Err(error) }
    }
    if vals.len() != 5 {
      return Err(corrupt(1, f"malformed schema row: expected 5 fields, found {vals.len()}"))
    }
    let kind = match vals[0] {
      value.SqlText(data) => decode_schema_text(data, "type")?,
      else => { return Err(corrupt(1, "malformed schema row: type is not text")) }
    }
    let name = match vals[1] {
      value.SqlText(data) => decode_schema_text(data, "name")?,
      else => { return Err(corrupt(1, "malformed schema row: name is not text")) }
    }
    let tbl_name = match vals[2] {
      value.SqlText(data) => decode_schema_text(data, "tbl_name")?,
      else => { return Err(corrupt(1, "malformed schema row: tbl_name is not text")) }
    }
    let root = match vals[3] {
      value.SqlInt(number) => {
        if number < 0 {
          return Err(corrupt(1, "malformed schema row: negative rootpage"))
        }
        number
      }
      else => { return Err(corrupt(1, "malformed schema row: rootpage is not an integer")) }
    }
    let sql = match vals[4] {
      value.SqlNull => null,
      value.SqlText(data) => decode_schema_text(data, "sql")?,
      else => { return Err(corrupt(1, "malformed schema row: sql is not text")) }
    }
    rows += [RawRow(rowid: item.rowid, kind: kind, name: name, tbl_name: tbl_name, root: root, sql: sql)]
  }
  Ok(rows)
}

proc validate_schema_rows(rows: List[RawRow], snapshot: cpage.Snapshot) -> Result[Unit, failure.DbError] {
  var names: Map[Bool] = {}
  var triggers: Map[Bool] = {}
  var roots: Map[Str] = {}
  for row in rows {
    let key = ascii_lower(row.name)
    if row.kind == "table" or row.kind == "index" or row.kind == "view" {
      match names.get(key) {
        Ok(_) => { return Err(corrupt(1, f"duplicate schema object name {row.name}")) },
        Err(_) => {}
      }
      names[key] = true
    } else if row.kind == "trigger" {
      match triggers.get(key) {
        Ok(_) => { return Err(corrupt(1, f"duplicate trigger name {row.name}")) },
        Err(_) => {}
      }
      triggers[key] = true
    } else {
      return Err(corrupt(1, f"malformed schema row: unknown object type {row.kind}"))
    }
    if row.kind == "view" or row.kind == "trigger" {
      if row.root != 0 {
        return Err(corrupt(1, f"{row.kind} {row.name} has root page {row.root}"))
      }
    } else {
      if row.kind == "index" and row.root < 2 {
        return Err(corrupt(1, f"index {row.name} has invalid root page {row.root}"))
      }
      if row.root > 0 {
        if row.root < 2 or row.root > snapshot.page_count {
          return Err(corrupt(row.root, f"invalid root page {row.root} for {row.name}"))
        }
        let root_key = f"{row.root}"
        match roots.get(root_key) {
          Ok(other) => { return Err(corrupt(row.root, f"root page {row.root} is shared by {other} and {row.name}")) },
          Err(_) => {}
        }
        roots[root_key] = row.name
      }
    }
  }
  Ok(())
}

proc check_root_kind(snapshot: cpage.Snapshot, page_number: Int, want_index: Bool, name: Str) -> Result[Unit, failure.DbError] {
  let image = source.read_page(snapshot, page_number)?
  let decoded = pagecodec.decode(image, page_number, snapshot.format.usable_size)?
  let matches = match decoded.kind {
    pagecodec.LeafIndex => want_index,
    pagecodec.InteriorIndex => want_index,
    pagecodec.LeafTable => !want_index,
    pagecodec.InteriorTable => !want_index
  }
  if !matches {
    if want_index {
      return Err(corrupt(page_number, f"root page {page_number} of {name} is not an index b-tree page"))
    } else {
      return Err(corrupt(page_number, f"root page {page_number} of {name} is not a table b-tree page"))
    }
  }
  Ok(())
}

pure table_constraint_tokens(sql_text: Str) -> List[Int] {
  let toks = token.tokenize(sql_text)
  var open_index = -1
  var i = 0
  while i < toks.len() and open_index < 0 {
    let tok = toks[i]
    match tok.kind {
      token.Op => if tok.text == "(" { open_index = i },
      else => {}
    }
    i += 1
  }
  if open_index < 0 {
    return []
  }
  var unique_before: List[Int] = []
  var p = open_index + 1
  var depth = 0
  var seg_start = p
  var seg_done = false
  while p < toks.len() and !seg_done {
    let tok = toks[p]
    var is_close = false
    var is_comma = false
    match tok.kind {
      token.Op => {
        if tok.text == "(" {
          depth += 1
        } else if tok.text == ")" {
          if depth == 0 {
            is_close = true
          } else {
            depth -= 1
          }
        } else if tok.text == "," and depth == 0 {
          is_comma = true
        }
      }
      else => {}
    }
    if is_close or is_comma {
      let first_tok = toks[seg_start]
      var table_constraint = false
      match first_tok.kind {
        token.Word => {
          table_constraint = token.is_keyword(first_tok, "constraint") or token.is_keyword(first_tok, "primary") or token.is_keyword(first_tok, "unique") or token.is_keyword(first_tok, "check") or token.is_keyword(first_tok, "foreign")
        }
        else => {}
      }
      if !table_constraint and seg_start < p {
        var unique_pos = -1
        var primary_pos = -1
        var q = seg_start
        var inner = 0
        while q < p {
          let item = toks[q]
          match item.kind {
            token.Op => {
              if item.text == "(" {
                inner += 1
              } else if item.text == ")" and inner > 0 {
                inner -= 1
              }
            }
            token.Word => {
              if inner == 0 {
                if unique_pos < 0 and token.is_keyword(item, "unique") {
                  unique_pos = q
                }
                if primary_pos < 0 and token.is_keyword(item, "primary") {
                  primary_pos = q
                }
              }
            }
            else => {}
          }
          q += 1
        }
        if unique_pos >= 0 and primary_pos >= 0 and unique_pos < primary_pos {
          unique_before += [1]
        } else {
          unique_before += [0]
        }
      }
      if is_close {
        seg_done = true
      } else {
        p += 1
        seg_start = p
      }
    } else {
      p += 1
    }
  }
  unique_before
}

pure unsupported_table(row: RawRow, feature: Str, message: Str) -> TableOutcome {
  TableUnsupported(UnsupportedObject(kind: "table", name: row.name, table: row.name, feature: feature, message: message))
}

pure fts_skip_space(text: Str, start: Int) -> Int {
  var pos = start
  let n = text.byte_len()
  while pos < n {
    let byte = text.byte_at(pos) ?? 0
    if byte == 32 or byte == 9 or byte == 10 or byte == 13 {
      pos += 1
    } else {
      return pos
    }
  }
  pos
}

pure fts_bare_byte(byte: Int) -> Bool {
  if byte >= 128 { return true }
  if byte == 26 { return true }
  if byte >= 48 and byte <= 57 { return true }
  if byte >= 65 and byte <= 90 { return true }
  if byte >= 97 and byte <= 122 { return true }
  byte == 95
}

pure fts_dequote(raw: Str) -> Str {
  if raw.byte_len() < 2 { return raw }
  let first = raw.byte_at(0) ?? 0
  if first == 39 {
    let inner = raw.byte_slice(offset: 1, length: raw.byte_len() - 2)
    inner.replace("''", with: "'")
  } else {
    dequote_single(raw)
  }
}

pure fts_gobble_word(text: Str, start_in: Int) -> Result[FtsGobble, failure.DbError] {
  let n = text.byte_len()
  let start = fts_skip_space(text, start_in)
  if start >= n {
    return Err(corrupt(1, "malformed fts5 table definition"))
  }
  let first = text.byte_at(start) ?? 0
  if first == 34 or first == 39 or first == 96 or first == 91 {
    let close = if first == 91 { 93 } else { first }
    var i = start + 1
    var closed = false
    while i < n and !closed {
      let byte = text.byte_at(i) ?? 0
      if byte == close {
        if i + 1 < n and (text.byte_at(i + 1) ?? 0) == close {
          i += 2
        } else {
          i += 1
          closed = true
        }
      } else {
        i += 1
      }
    }
    if !closed {
      return Err(corrupt(1, "malformed fts5 table definition"))
    }
    let raw = text.byte_slice(offset: start, length: i - start)
    return Ok(FtsGobble(word: fts_dequote(raw), next: i))
  }
  var j = start
  while j < n and fts_bare_byte(text.byte_at(j) ?? 0) {
    j += 1
  }
  if j == start {
    return Err(corrupt(1, "malformed fts5 table definition"))
  }
  Ok(FtsGobble(word: text.byte_slice(offset: start, length: j - start), next: j))
}

proc fts5_column_names(args: List[Str]) -> Result[List[Str], failure.DbError] {
  var columns: List[Str] = []
  for raw in args {
    let n = raw.byte_len()
    let first = fts_gobble_word(raw, 0)?
    var pos = fts_skip_space(raw, first.next)
    if pos < n and (raw.byte_at(pos) ?? 0) == 61 {
      continue
    }
    if pos < n {
      let second = fts_gobble_word(raw, pos)?
      pos = fts_skip_space(raw, second.next)
      if pos != n or ascii_lower(second.word) != "unindexed" {
        return Err(corrupt(1, "malformed fts5 column option"))
      }
    }
    columns += [first.word]
  }
  if columns.len() == 0 {
    return Err(corrupt(1, "fts5 table has no columns"))
  }
  Ok(columns)
}

pure fts5_column_def(name: Str) -> ast.ColumnDef {
  ast.ColumnDef(name: name, declared_type: null, primary_key: false, primary_key_descending: false, primary_key_conflict: ast.ConflictDefault, autoincrement: false, not_null: false, not_null_conflict: ast.ConflictDefault, unique: false, unique_conflict: ast.ConflictDefault, default_value: null, default_text: null, collation: null, checks: [], references: null, generated: null)
}

proc resolve_virtual_table(row: RawRow, sql_text: Str, virtual: ast.CreateVirtual) -> Result[TableOutcome, failure.DbError] {
  if !ascii_equal(virtual.module_name, "fts5") {
    return Ok(unsupported_table(row, "virtual table", f"virtual table module {virtual.module_name} is not supported"))
  }
  if virtual.name.schema != null and !ascii_equal(virtual.name.schema ?? "", "main") {
    return Ok(unsupported_table(row, "virtual table", "virtual table schema is not supported"))
  }
  if !ascii_equal(virtual.name.name, row.name) or !ascii_equal(row.tbl_name, row.name) {
    return Err(corrupt(1, f"malformed schema row: table {row.name} name mismatch"))
  }
  if row.root != 0 {
    return Err(corrupt(1, f"malformed schema row: virtual table {row.name} has root page {row.root}"))
  }
  let names = fts5_column_names(virtual.args)?
  var columns: List[schema.Column] = []
  var defs: List[ast.ColumnDef] = []
  var seen: Map[Bool] = {}
  for column_name in names {
    let key = ascii_lower(column_name)
    if seen.get(key) is Ok(_) {
      return Err(corrupt(1, f"malformed schema row: duplicate column {column_name} in table {row.name}"))
    }
    seen[key] = true
    let definition = fts5_column_def(column_name)
    defs += [definition]
    columns += [schema.Column(definition: definition, affinity: value.BlobAffinity, collation: value.Binary, hidden: false)]
  }
  let body = ast.TableBody(columns: defs, keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false)
  let table = schema.Table(name: row.name, root_page: 0, columns: columns, body: body, rowid_alias: null, indexes: [], sql: sql_text)
  Ok(TableSupported(TableBuild(name: row.name, row: row, table: table, body: body, autos: [], explicit: [])))
}

pure pk_alias_like(keys: List[KeySpec], column_level: Bool, columns: List[schema.Column]) -> Bool {
  if keys.len() != 1 {
    return false
  }
  let position = keys[0].column
  if position == null {
    return false
  }
  let pos = position ?? 0
  let col = columns[pos]
  let type_text = col.definition.declared_type ?? ""
  if ascii_lower(type_text) != "integer" {
    return false
  }
  if column_level and keys[0].descending {
    return false
  }
  true
}

proc resolve_constraint_keys(indexed: List[ast.IndexedColumn], columns: List[schema.Column], table_name: Str) -> Result[List[KeySpec], failure.DbError] {
  var keys: List[KeySpec] = []
  for part in indexed {
    match part.expr {
      ast.Column(reference) => {
        if reference.schema != null or reference.table != null {
          return Err(corrupt(1, f"malformed constraint on {table_name}: qualified column"))
        }
        let position = column_position(columns, reference.name)
        if position == null {
          return Err(corrupt(1, f"malformed constraint on {table_name}: unknown column {reference.name}"))
        }
        let pos = position ?? 0
        let col = columns[pos]
        var collation = col.collation
        if part.collation != null {
          let name = part.collation ?? ""
          collation = collation_from_name(name)?
        }
        keys += [KeySpec(column: pos, expr: part.expr, collation: collation, descending: part.descending)]
      }
      else => { return Err(corrupt(1, f"malformed constraint on {table_name}: expressions are not allowed")) }
    }
  }
  Ok(keys)
}

proc resolve_table(row: RawRow, snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[TableOutcome, failure.DbError] {
  if row.sql == null {
    return Err(corrupt(1, f"malformed schema row: table {row.name} has no sql"))
  }
  let sql_text = row.sql ?? ""
  let parsed = match parse_schema_sql(sql_text, limits) {
    Err(failure.DbError.Unsupported {feature, message}) => { return Ok(unsupported_table(row, feature, message)) },
    Err(error) => { return Err(error) },
    Ok(value) => value
  }
  let create = match parsed.statement {
    ast.MakeVirtual(virtual) => { return resolve_virtual_table(row, sql_text, virtual) },
    ast.MakeTable(table) => table,
    else => { return Err(corrupt(1, f"malformed schema row: table {row.name} sql is not CREATE TABLE")) }
  }
  let name = create.name.name
  if !ascii_equal(name, row.name) or !ascii_equal(row.tbl_name, row.name) {
    return Err(corrupt(1, f"malformed schema row: table {row.name} name mismatch"))
  }
  if row.root == 0 {
    return Err(corrupt(1, f"malformed schema row: table {row.name} has no root page"))
  }
  let body = match create.definition {
    ast.DefineColumns(columns) => columns,
    ast.DefineSelect(_) => { return Ok(unsupported_table(row, "create table as select", "CREATE TABLE AS SELECT schema format is not supported")) }
  }
  var columns: List[schema.Column] = []
  var seen_columns: Map[Bool] = {}
  var has_both_pk_unique = false
  for item in body.columns {
    if item.generated != null {
      return Ok(unsupported_table(row, "generated column", f"generated column {item.name} is not supported"))
    }
    let normalized = normalize_declared_type(item.declared_type)
    let type_text = normalized ?? ""
    let col_affinity = affinity.affinity_from_declared_type(bytes.from_text(type_text))
    if body.strict {
      match affinity.strict_type(bytes.from_text(type_text)) {
        Ok(_) => {},
        Err(_) => { return Err(corrupt(1, f"STRICT table {row.name} has invalid type for column {item.name}")) }
      }
    }
    var col_collation = value.Binary
    if item.collation != null {
      let coll_name = item.collation ?? ""
      match collation_from_name(coll_name) {
        Ok(found) => { col_collation = found },
        Err(failure.DbError.Unsupported {feature, message}) => { return Ok(unsupported_table(row, feature, message)) },
        Err(error) => { return Err(error) }
      }
    }
    let col_key = ascii_lower(item.name)
    match seen_columns.get(col_key) {
      Ok(_) => { return Err(corrupt(1, f"malformed schema row: duplicate column {item.name} in table {row.name}")) },
      Err(_) => {}
    }
    seen_columns[col_key] = true
    if item.primary_key and item.unique {
      has_both_pk_unique = true
    }
    let updated = ast.ColumnDef(name: item.name, declared_type: normalized, primary_key: item.primary_key, primary_key_descending: item.primary_key_descending, primary_key_conflict: item.primary_key_conflict, autoincrement: item.autoincrement, not_null: item.not_null, not_null_conflict: item.not_null_conflict, unique: item.unique, unique_conflict: item.unique_conflict, default_value: item.default_value, default_text: item.default_text, collation: item.collation, checks: item.checks, references: item.references, generated: item.generated)
    columns += [schema.Column(definition: updated, affinity: col_affinity, collation: col_collation, hidden: false)]
  }
  var orders: List[Int] = []
  if has_both_pk_unique {
    orders = table_constraint_tokens(sql_text)
  }
  var candidates: List[KeyCandidate] = []
  var delayed_candidates: List[KeyCandidate] = []
  var pk_count = 0
  var pk_candidate: KeyCandidate? = null
  for i in range(columns.len()) {
    let col = columns[i]
    let def = col.definition
    let unique_before = i < orders.len() and orders[i] == 1
    if def.primary_key and (!def.unique or !unique_before) {
      let key = KeySpec(column: i, expr: column_expr(def.name), collation: col.collation, descending: def.primary_key_descending)
      let candidate = KeyCandidate(keys: [key], origin: "pk", column_level: true)
      if body.without_rowid and pk_alias_like(candidate.keys, true, columns) {
        delayed_candidates += [candidate]
      } else {
        candidates += [candidate]
      }
      pk_count += 1
      pk_candidate = candidate
    }
    if def.unique {
      let key = KeySpec(column: i, expr: column_expr(def.name), collation: col.collation, descending: false)
      candidates += [KeyCandidate(keys: [key], origin: "u", column_level: true)]
    }
    if def.primary_key and def.unique and unique_before {
      let key = KeySpec(column: i, expr: column_expr(def.name), collation: col.collation, descending: def.primary_key_descending)
      let candidate = KeyCandidate(keys: [key], origin: "pk", column_level: true)
      if body.without_rowid and pk_alias_like(candidate.keys, true, columns) {
        delayed_candidates += [candidate]
      } else {
        candidates += [candidate]
      }
      pk_count += 1
      pk_candidate = candidate
    }
  }
  for constraint in body.keys {
    let keys = match resolve_constraint_keys(constraint.columns, columns, row.name) {
      Ok(resolved) => resolved,
      Err(failure.DbError.Unsupported {feature, message}) => { return Ok(unsupported_table(row, feature, message)) },
      Err(error) => { return Err(error) }
    }
    if keys.len() > limits.columns {
      return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many index columns"))
    }
    let origin = if constraint.primary { "pk" } else { "u" }
    var candidate = KeyCandidate(keys: keys, origin: origin, column_level: false)
    if constraint.primary and body.without_rowid and pk_alias_like(keys, false, columns) {
      let pos = keys[0].column ?? 0
      let adjusted = KeySpec(column: pos, expr: keys[0].expr, collation: columns[pos].collation, descending: keys[0].descending)
      candidate = KeyCandidate(keys: [adjusted], origin: "pk", column_level: false)
      delayed_candidates += [candidate]
    } else {
      candidates += [candidate]
    }
    if constraint.primary {
      pk_count += 1
      pk_candidate = candidate
    }
  }
  for candidate in delayed_candidates {
    candidates += [candidate]
  }
  if pk_count > 1 {
    return Err(corrupt(1, f"malformed schema row: table {row.name} has more than one primary key"))
  }
  if body.without_rowid and pk_count == 0 {
    return Err(corrupt(1, f"malformed schema row: WITHOUT ROWID table {row.name} has no primary key"))
  }
  var rowid_alias: Int? = null
  if !body.without_rowid and pk_count == 1 and pk_candidate != null {
    let pk = pk_candidate ?? KeyCandidate(keys: [], origin: "pk", column_level: false)
    if pk.keys.len() == 1 {
      let only = pk.keys[0]
      let position = only.column
      if position != null {
        let pos = position ?? 0
        let col = columns[pos]
        let declared = col.definition.declared_type
        let type_text = declared ?? ""
        let is_integer = ascii_lower(type_text) == "integer"
        let desc_exception = pk.column_level and only.descending
        if is_integer and !desc_exception {
          rowid_alias = pos
        }
      }
    }
  }
  var autos: List[AutoSpec] = []
  var next_auto = 1
  for candidate in candidates {
    let is_pk = candidate.origin == "pk"
    if is_pk and rowid_alias != null {
      continue
    }
    let duplicate = duplicate_auto(autos, candidate.keys)
    if duplicate >= 0 {
      if is_pk {
        let existing = autos[duplicate]
        let synthetic = if body.without_rowid { true } else { existing.synthetic }
        autos[duplicate] = AutoSpec(name: existing.name, keys: existing.keys, synthetic: synthetic, origin: "pk")
      }
    } else {
      let synthetic = is_pk and body.without_rowid
      let auto_name = f"sqlite_autoindex_{name}_{next_auto}"
      next_auto += 1
      autos += [AutoSpec(name: auto_name, keys: candidate.keys, synthetic: synthetic, origin: candidate.origin)]
    }
  }
  check_root_kind(snapshot, row.root, body.without_rowid, row.name)?
  let table = schema.Table(name: name, root_page: row.root, columns: columns, body: body, rowid_alias: rowid_alias, indexes: [], sql: sql_text)
  Ok(TableSupported(TableBuild(name: name, row: row, table: table, body: body, autos: autos, explicit: [])))
}

pure same_auto_signature(left: List[KeySpec], right: List[KeySpec]) -> Bool {
  if left.len() != right.len() {
    return false
  }
  for i in range(left.len()) {
    let lc = left[i].column ?? -1
    let rc = right[i].column ?? -1
    if lc != rc {
      return false
    }
    if left[i].collation != right[i].collation {
      return false
    }
  }
  true
}

pure duplicate_auto(autos: List[AutoSpec], keys: List[KeySpec]) -> Int {
  var found = -1
  var i = 0
  while i < autos.len() and found < 0 {
    if same_auto_signature(autos[i].keys, keys) {
      found = i
    }
    i += 1
  }
  found
}

pure auto_to_index(table: schema.Table, auto: AutoSpec, root: Int) -> schema.Index {
  var keys: List[schema.IndexKey] = []
  for key in auto.keys {
    keys += [schema.IndexKey(column: key.column, expr: key.expr, collation: key.collation, descending: key.descending)]
  }
  schema.Index(name: auto.name, table: table.name, root_page: root, unique: true, automatic: true, keys: keys, filter: null, sql: null)
}

proc resolve_explicit_index(row: RawRow, build: TableBuild, snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[IndexOutcome, failure.DbError] {
  if row.sql == null {
    return Err(corrupt(1, f"malformed schema row: index {row.name} has no sql"))
  }
  let sql_text = row.sql ?? ""
  let parsed = match parse_schema_sql(sql_text, limits) {
    Err(failure.DbError.Unsupported {feature, message}) => { return Ok(IndexUnsupported(UnsupportedObject(kind: "index", name: row.name, table: row.tbl_name, feature: feature, message: message))) },
    Err(error) => { return Err(error) },
    Ok(value) => value
  }
  let create = match parsed.statement {
    ast.MakeIndex(index) => index,
    else => { return Err(corrupt(1, f"malformed schema row: index {row.name} sql is not CREATE INDEX")) }
  }
  if !ascii_equal(create.name.name, row.name) or !ascii_equal(create.table, build.name) or !ascii_equal(row.tbl_name, build.name) {
    return Err(corrupt(1, f"malformed schema row: index {row.name} name or table mismatch"))
  }
  if create.columns.len() > limits.columns {
    return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many index columns"))
  }
  var keys: List[schema.IndexKey] = []
  for part in create.columns {
    var collation = value.Binary
    var column_index: Int? = null
    match part.expr {
      ast.Column(reference) => {
        let position = column_position(build.table.columns, reference.name)
        if position == null {
          return Err(corrupt(1, f"malformed schema row: index {row.name} names unknown column {reference.name}"))
        }
        let pos = position ?? 0
        column_index = pos
        collation = build.table.columns[pos].collation
      }
      else => {}
    }
    if part.collation != null {
      let coll_name = part.collation ?? ""
      match collation_from_name(coll_name) {
        Ok(found) => { collation = found },
        Err(failure.DbError.Unsupported {feature, message}) => { return Ok(IndexUnsupported(UnsupportedObject(kind: "index", name: row.name, table: row.tbl_name, feature: feature, message: message))) },
        Err(error) => { return Err(error) }
      }
    }
    keys += [schema.IndexKey(column: column_index, expr: part.expr, collation: collation, descending: part.descending)]
  }
  check_root_kind(snapshot, row.root, true, row.name)?
  let index = schema.Index(name: row.name, table: build.name, root_page: row.root, unique: create.unique, automatic: false, keys: keys, filter: create.filter, sql: sql_text)
  Ok(IndexSupported(index))
}

enum IndexOutcome { IndexSupported(schema.Index), IndexUnsupported(UnsupportedObject) }
enum ViewOutcome { ViewSupported(schema.View), ViewUnsupported(UnsupportedObject) }
enum TriggerOutcome { TriggerSupported(schema.Trigger), TriggerUnsupported(UnsupportedObject) }

proc resolve_view(row: RawRow, limits: transaction.Limits) -> Result[ViewOutcome, failure.DbError] {
  if row.sql == null {
    return Err(corrupt(1, f"malformed schema row: view {row.name} has no sql"))
  }
  let sql_text = row.sql ?? ""
  let parsed = match parse_schema_sql(sql_text, limits) {
    Err(failure.DbError.Unsupported {feature, message}) => { return Ok(ViewUnsupported(UnsupportedObject(kind: "view", name: row.name, table: row.name, feature: feature, message: message))) },
    Err(error) => { return Err(error) },
    Ok(value) => value
  }
  let view = match parsed.statement {
    ast.MakeView(definition) => definition,
    else => { return Err(corrupt(1, f"malformed schema row: view {row.name} sql is not CREATE VIEW")) }
  }
  if !ascii_equal(view.name.name, row.name) or !ascii_equal(row.tbl_name, row.name) {
    return Err(corrupt(1, f"malformed schema row: view {row.name} name mismatch"))
  }
  Ok(ViewSupported(schema.View(name: row.name, definition: view, sql: sql_text)))
}

proc resolve_trigger(row: RawRow, limits: transaction.Limits) -> Result[TriggerOutcome, failure.DbError] {
  if row.sql == null {
    return Err(corrupt(1, f"malformed schema row: trigger {row.name} has no sql"))
  }
  let sql_text = row.sql ?? ""
  let parsed = match parse_schema_sql(sql_text, limits) {
    Err(failure.DbError.Unsupported {feature, message}) => { return Ok(TriggerUnsupported(UnsupportedObject(kind: "trigger", name: row.name, table: row.tbl_name, feature: feature, message: message))) },
    Err(error) => { return Err(error) },
    Ok(value) => value
  }
  let trigger = match parsed.statement {
    ast.MakeTrigger(definition) => definition,
    else => { return Err(corrupt(1, f"malformed schema row: trigger {row.name} sql is not CREATE TRIGGER")) }
  }
  if !ascii_equal(trigger.name.name, row.name) or !ascii_equal(trigger.table.name, row.tbl_name) {
    return Err(corrupt(1, f"malformed schema row: trigger {row.name} name mismatch"))
  }
  Ok(TriggerSupported(schema.Trigger(name: row.name, definition: trigger, sql: sql_text)))
}

## Loads and validates a database catalog, keeping unsupported objects beside the supported schema.
export proc load_catalog(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[Catalog, failure.DbError] {
  let cookie = read_cookie(snapshot)?
  let rows = match read_schema_rows(snapshot, limits) {
    Ok(values) => values,
    Err(error) => { return Err(to_db_error(error)) }
  }
  validate_schema_rows(rows, snapshot)?
  var unsupported: Map[UnsupportedObject] = {}
  var unsupported_tables: Map[Bool] = {}
  var all_names: Map[Bool] = {}
  for row in rows {
    if row.kind == "table" or row.kind == "index" or row.kind == "view" {
      all_names[ascii_lower(row.name)] = true
    }
  }
  var builds: Map[TableBuild] = {}
  for row in rows {
    if row.kind == "table" {
      match resolve_table(row, snapshot, limits)? {
        TableSupported(build) => { builds[ascii_lower(build.name)] = build },
        TableUnsupported(object) => {
          unsupported[ascii_lower(object.name)] = object
          unsupported_tables[ascii_lower(row.name)] = true
          unsupported_tables[ascii_lower(row.tbl_name)] = true
        }
      }
    }
  }
  for row in rows {
    if row.kind == "index" and row.sql != null {
      let table_key = ascii_lower(row.tbl_name)
      match builds.get(table_key) {
        Ok(build) => {
          match resolve_explicit_index(row, build, snapshot, limits)? {
            IndexSupported(index) => {
              var updated = build
              updated.explicit += [index]
              builds[table_key] = updated
            },
            IndexUnsupported(object) => { unsupported[ascii_lower(object.name)] = object }
          }
        },
        Err(_) => {
          if unsupported_tables.get(table_key) is Err(_) {
            return Err(corrupt(1, f"malformed schema row: index {row.name} references missing table {row.tbl_name}"))
          }
        }
      }
    }
  }
  var views: Map[schema.View] = {}
  var triggers: Map[schema.Trigger] = {}
  for row in rows {
    if row.kind == "view" {
      match resolve_view(row, limits)? {
        ViewSupported(view) => { views[ascii_lower(view.name)] = view },
        ViewUnsupported(object) => { unsupported[ascii_lower(object.name)] = object }
      }
    } else if row.kind == "trigger" {
      match resolve_trigger(row, limits)? {
        TriggerSupported(trigger) => { triggers[ascii_lower(trigger.name)] = trigger },
        TriggerUnsupported(object) => { unsupported[ascii_lower(object.name)] = object }
      }
    }
  }
  var auto_rows: Map[RawRow] = {}
  var auto_order: List[Str] = []
  for row in rows {
    if row.kind == "index" and row.sql == null {
      let key = ascii_lower(row.name)
      auto_rows[key] = row
      auto_order += [key]
    }
  }
  var matched_auto: Map[Bool] = {}
  var origins: Map[Str] = {}
  var tables: Map[schema.Table] = {}
  let build_keys = builds.keys()
  for build_key in build_keys {
    match builds.get(build_key) {
      Ok(build) => {
        var indexes: List[schema.Index] = []
        for auto in build.autos {
          if auto.synthetic {
            let synthetic_key = ascii_lower(auto.name)
            if all_names.get(synthetic_key) is Ok(_) {
              return Err(corrupt(1, f"malformed schema row: automatic index name {auto.name} collides with another object"))
            }
            origins[synthetic_key] = auto.origin
            indexes += [auto_to_index(build.table, auto, build.table.root_page)]
          } else {
            let auto_key = ascii_lower(auto.name)
            match auto_rows.get(auto_key) {
              Ok(auto_row) => {
                if !ascii_equal(auto_row.tbl_name, build.name) {
                  return Err(corrupt(1, f"malformed schema row: automatic index {auto_row.name} belongs to {auto_row.tbl_name}, not {build.name}"))
                }
                check_root_kind(snapshot, auto_row.root, true, auto_row.name)?
                matched_auto[auto_key] = true
                origins[auto_key] = auto.origin
                indexes += [auto_to_index(build.table, auto, auto_row.root)]
              },
              Err(_) => {
                return Err(corrupt(1, f"malformed schema row: missing automatic index {auto.name} for table {build.name}"))
              }
            }
          }
        }
        for index in build.explicit {
          origins[ascii_lower(index.name)] = "c"
          indexes += [index]
        }
        let base_table = build.table
        let table = schema.Table(name: base_table.name, root_page: base_table.root_page, columns: base_table.columns, body: base_table.body, rowid_alias: base_table.rowid_alias, indexes: indexes, sql: base_table.sql)
        tables[ascii_lower(table.name)] = table
      },
      Err(_) => {}
    }
  }
  for auto_key in auto_order {
    if matched_auto.get(auto_key) is Ok(_) {
      continue
    }
    match auto_rows.get(auto_key) {
      Ok(auto_row) => {
        if unsupported_tables.get(ascii_lower(auto_row.tbl_name)) is Err(_) {
          return Err(corrupt(1, f"malformed schema row: automatic index {auto_row.name} has no matching constraint"))
        }
      },
      Err(_) => {}
    }
  }
  let loaded = schema.Schema(cookie: cookie, tables: tables, views: views, triggers: triggers)
  Ok(Catalog(schema: loaded, unsupported: unsupported, origins: origins))
}

## Loads the supported schema objects of a database.
export proc load(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[schema.Schema, failure.DbError] {
  let catalog = load_catalog(snapshot, limits)?
  Ok(catalog.schema)
}

## Looks up a supported table by ASCII case-insensitive name, failing Unsupported for a skipped object.
export proc find_table(catalog: Catalog, name: Str) -> Result[schema.Table?, failure.DbError] {
  let key = ascii_lower(name)
  match catalog.unsupported.get(key) {
    Ok(object) => {
      return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
    }
    Err(_) => {}
  }
  match catalog.schema.tables.get(key) {
    Ok(table) => {
      let found: schema.Table? = table
      Ok(found)
    }
    Err(_) => {
      let missing: schema.Table? = null
      Ok(missing)
    }
  }
}

pure negate_default(text: value.Value) -> Result[value.Value, failure.DbError] {
  match text {
    value.SqlNull => Ok(value.SqlNull),
    value.SqlInt(number) => {
      if number == -9223372036854775807 - 1 {
        Ok(value.SqlReal(number.float()))
      } else {
        Ok(value.SqlInt(-number))
      }
    },
    value.SqlReal(number) => Ok(value.SqlReal(-number)),
    else => Err(failure.DbError.Unsupported(feature: "default expression", message: "unary default operand is not numeric"))
  }
}

pure eval_default(expr: ast.Expr) -> Result[value.Value, failure.DbError] {
  match expr {
    ast.Literal(item) => Ok(item),
    ast.Boolean(flag) => Ok(if flag { value.SqlInt(1) } else { value.SqlInt(0) }),
    ast.Unary(op, inner) => {
      match op {
        ast.Negate => {
          let item = eval_default(inner)?
          negate_default(item)
        },
        ast.Identity => eval_default(inner),
        else => Err(failure.DbError.Unsupported(feature: "default expression", message: "non-literal column default is not supported"))
      }
    },
    ast.Cast(inner, type_name) => {
      let item = eval_default(inner)?
      affinity.cast_value(item, bytes.from_text(type_name))
    },
    ast.Collate(inner, _) => eval_default(inner),
    else => Err(failure.DbError.Unsupported(feature: "default expression", message: "non-literal column default is not supported"))
  }
}

pure column_default(col: schema.Column) -> Result[value.Value, failure.DbError] {
  if col.definition.default_value == null {
    return Ok(affinity.apply_for_storage(col.affinity, value.SqlNull))
  }
  let expr = col.definition.default_value ?? ast.Literal(value.SqlNull)
  let raw = eval_default(expr)?
  Ok(affinity.apply_for_storage(col.affinity, raw))
}

pure convert_stored(affinity_kind: value.Affinity, item: value.Value) -> value.Value {
  match affinity_kind {
    value.RealAffinity => match item {
      value.SqlInt(number) => value.SqlReal(number.float()),
      else => item
    },
    else => item
  }
}

pure rowid_positions(column_count: Int) -> List[Int] {
  var positions: List[Int] = []
  for i in range(column_count) {
    positions += [i]
  }
  positions
}

pure storage_positions(column_count: Int, pk_positions: List[Int]) -> Result[List[Int], failure.DbError] {
  if pk_positions.len() == 0 {
    return Err(corrupt(1, "WITHOUT ROWID table has no primary key columns"))
  }
  var positions: List[Int] = []
  for _ in range(column_count) {
    positions += [-1]
  }
  var next = 0
  for pos in pk_positions {
    if pos < 0 or pos >= column_count {
      return Err(corrupt(1, "primary key column position is out of range"))
    }
    if positions[pos] != -1 {
      return Err(corrupt(1, "duplicate primary key column"))
    }
    positions[pos] = next
    next += 1
  }
  for declared in range(column_count) {
    if positions[declared] == -1 {
      positions[declared] = next
      next += 1
    }
  }
  Ok(positions)
}

pure synthetic_index(resolved: schema.Table) -> Result[schema.Index, failure.DbError] {
  for index in resolved.indexes {
    if index.automatic and index.root_page == resolved.root_page {
      return Ok(index)
    }
  }
  Err(corrupt(resolved.root_page, f"WITHOUT ROWID table {resolved.name} has no primary key index"))
}

pure primary_layout(resolved: schema.Table, primary: schema.Index) -> Result[List[Int], failure.DbError] {
  var positions: List[Int] = []
  for key in primary.keys {
    if key.column == null {
      return Err(corrupt(resolved.root_page, f"WITHOUT ROWID table {resolved.name} has an expression primary key"))
    }
    positions += [key.column ?? 0]
  }
  Ok(positions)
}

pure primary_parts(primary: schema.Index) -> List[ordering.KeyPart] {
  var parts: List[ordering.KeyPart] = []
  for key in primary.keys {
    parts += [ordering.KeyPart(collation: key.collation, descending: key.descending)]
  }
  parts
}

pure map_row_values(table: schema.Table, raw: List[value.Value], rowid: Int?, positions: List[Int]) -> Result[List[value.Value], failure.DbError] {
  var out: List[value.Value] = []
  for i in range(table.columns.len()) {
    let col = table.columns[i]
    let pos = positions[i]
    var cell = value.SqlNull
    var is_alias = false
    if table.rowid_alias != null {
      let alias = table.rowid_alias ?? -1
      if alias == i and rowid != null {
        cell = value.SqlInt(rowid ?? 0)
        is_alias = true
      }
    }
    if !is_alias {
      if pos >= 0 and pos < raw.len() {
        cell = convert_stored(col.affinity, raw[pos])
      } else {
        cell = column_default(col)?
      }
    }
    out += [cell]
  }
  Ok(out)
}

pure decode_row_record(data: Bytes, root: Int) -> Result[List[value.Value], failure.DbError] {
  match record.decode(data) {
    Ok(values) => Ok(values),
    Err(failure.DbError.Corrupt {message, ..}) => Err(corrupt(root, message)),
    Err(error) => Err(error)
  }
}

## Streams typed rows of a resolved table from one snapshot in table or WITHOUT ROWID order.
export stream scan_rows(snapshot: cpage.Snapshot, resolved: schema.Table, max_payload: Int) -> Stream[schema.Row] {
  if resolved.body.without_rowid {
    let primary = synthetic_index(resolved)?
    let parts = primary_parts(primary)
    let pk_positions = primary_layout(resolved, primary)?
    let positions = storage_positions(resolved.columns.len(), pk_positions)?
    for entry in index.scan(snapshot, resolved.root_page, parts, tree.Forward, max_payload) {
      let values = map_row_values(resolved, entry.values, null, positions)?
      yield schema.Row(rowid: null, values: values)
    }
  } else {
    let positions = rowid_positions(resolved.columns.len())
    for item in table.scan(snapshot, resolved.root_page, tree.Forward, null, max_payload) {
      let raw = decode_row_record(item.record, resolved.root_page)?
      let values = map_row_values(resolved, raw, item.rowid, positions)?
      yield schema.Row(rowid: item.rowid, values: values)
    }
  }
}

proc find_required(catalog: Catalog, name: Str) -> Result[schema.Table, failure.DbError] {
  let key = ascii_lower(name)
  match catalog.unsupported.get(key) {
    Ok(object) => {
      return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
    }
    Err(_) => {}
  }
  match catalog.schema.tables.get(key) {
    Ok(found) => Ok(found),
    Err(_) => Err(failure.DbError.Sql(message: "no such table: " + name))
  }
}

## Opens a pulled row stream over a table by ASCII case-insensitive name.
export proc table_rows(catalog: Catalog, snapshot: cpage.Snapshot, name: Str, max_payload: Int) -> Result[Stream[schema.Row], failure.DbError] {
  let resolved = find_required(catalog, name)?
  Ok(scan_rows(snapshot, resolved, max_payload))
}

## Returns the complete index ordering: declared keys plus the appended rowid or WITHOUT ROWID primary-key parts.
export pure index_key_parts(resolved: schema.Table, target: schema.Index) -> Result[List[ordering.KeyPart], failure.DbError] {
  var parts: List[ordering.KeyPart] = []
  for key in target.keys {
    parts += [ordering.KeyPart(collation: key.collation, descending: key.descending)]
  }
  if resolved.body.without_rowid {
    if target.automatic and target.root_page == resolved.root_page {
      return Ok(parts)
    }
    let primary = synthetic_index(resolved)?
    for key in primary.keys {
      var covered = false
      for existing in target.keys {
        let left_col = existing.column ?? -99
        let right_col = key.column ?? -98
        if left_col == right_col and existing.collation == key.collation {
          covered = true
        }
      }
      if !covered {
        let appended_desc = if target.automatic { false } else { key.descending }
        parts += [ordering.KeyPart(collation: key.collation, descending: appended_desc)]
      }
    }
  } else {
    parts += [ordering.KeyPart(collation: value.Binary, descending: false)]
  }
  Ok(parts)
}
