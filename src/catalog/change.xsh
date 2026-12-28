##! DROP and ALTER TABLE over a snapshot: removes tables, indexes, views and triggers, renames tables and columns rewriting dependent SQL as SQLite does, adds columns, drops columns while rewriting table rows, raises the schema cookie and returns the next snapshot with its loaded schema. Temporary objects, virtual tables and unsupported schema objects fail closed before any change.

use src.catalog.catalog
use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.relation
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.rel.dml.foreign_key
use src.rel.value.affinity
use src.sql.token
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.space
use src.storage.tree.index as tree_index
use src.storage.tree.index_write
use src.storage.tree.source
use src.storage.tree.table as tree_table
use src.storage.tree.table_write
use src.storage.tree.types as tree

## The updated snapshot and the schema loaded from it after a DROP or ALTER statement.
export type ChangeResult = {snapshot: cpage.Snapshot, schema: schema.Schema}

type Entry = {rowid: Int, kind: Str, name: Str, tbl_name: Str, root: Int, sql: Str?}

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
    Ok(data) => data.decode_lossy(),
    Err(_) => text
  }
}

pure ascii_equal(left: Str, right: Str) -> Bool {
  ascii_lower(left) == ascii_lower(right)
}

pure table_is_referenced(cat: catalog.Catalog, name: Str) -> Bool {
  for {key: ignored, value: child} in cat.schema.tables {
    for column in child.columns {
      if column.definition.references != null {
        let ref = column.definition.references ?? ast.ForeignKey(columns: [], table: "", parent_columns: [], on_delete: ast.NoAction, on_update: ast.NoAction, deferred: false)
        if ascii_equal(ref.table, name) { return true }
      }
    }
    for fk in child.body.foreign_keys {
      if ascii_equal(fk.table, name) { return true }
    }
  }
  false
}

pure empty_facts() -> relation.Facts {
  relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0)
}

proc collect_table_rows_for_delete(snapshot: cpage.Snapshot, table: schema.Table, cap: Int) -> Result[List[schema.Row], failure.DbError] {
  var out: List[schema.Row] = []
  let attempt = try {
    for row in catalog.scan_rows(snapshot, table, cap) {
      out += [row]
    }
    Ok(())
  }
  match attempt {
    Ok(_) => Ok(out),
    Err(error) => Err(to_db_error(error)),
  }
}

pure max_payload(limits: transaction.Limits) -> Int {
  limits.value_bytes + limits.sql_bytes + 4096
}

pure is_untouchable(cat: catalog.Catalog, key: Str) -> Bool {
  match cat.unsupported.get(key) {
    Ok(_) => true,
    Err(_) => match cat.schema.tables.get(key) {
      Ok(table) => table.root_page == 0,
      Err(_) => false,
    },
  }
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
    else => failure.DbError.Misuse(message: "unclassified change error")
  }
}

pure decode_schema_text(data: Bytes, what: Str) -> Result[Str, failure.DbError] {
  match data.utf8() {
    Ok(text) => Ok(text),
    Err(_) => Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: " + what + " is not valid UTF-8"))
  }
}

proc read_entries_raw(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[List[Entry]] {
  let cap = max_payload(limits)
  var rows: List[Entry] = []
  for item in tree_table.scan(snapshot, 1, tree.Forward, null, cap) {
    let vals = match record.decode(item.record) {
      Ok(decoded) => decoded,
      Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: " + message)) },
      Err(error) => { return Err(error) },
    }
    if vals.len() != 5 {
      return Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: expected 5 fields, found {vals.len()}"))
    }
    let kind = match vals[0] {
      value.SqlText(data) => decode_schema_text(data, "type")?,
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: type is not text")) },
    }
    let name = match vals[1] {
      value.SqlText(data) => decode_schema_text(data, "name")?,
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: name is not text")) },
    }
    let tbl_name = match vals[2] {
      value.SqlText(data) => decode_schema_text(data, "tbl_name")?,
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: tbl_name is not text")) },
    }
    let root = match vals[3] {
      value.SqlInt(number) => if number < 0 {
        return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: negative rootpage"))
      } else {
        number
      },
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: rootpage is not an integer")) },
    }
    let sql = match vals[4] {
      value.SqlNull => null,
      value.SqlText(data) => decode_schema_text(data, "sql")?,
      else => { return Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: sql is not text")) },
    }
    rows += [Entry(rowid: item.rowid, kind: kind, name: name, tbl_name: tbl_name, root: root, sql: sql)]
  }
  Ok(rows)
}

proc read_entries(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[List[Entry], failure.DbError] {
  match read_entries_raw(snapshot, limits) {
    Ok(rows) => Ok(rows),
    Err(error) => Err(to_db_error(error)),
  }
}

pure find_kind(entries: List[Entry], kind: Str, name: Str) -> Entry? {
  let key = ascii_lower(name)
  var found: Entry? = null
  for entry in entries {
    if found == null and entry.kind == kind and ascii_lower(entry.name) == key {
      let hit: Entry? = entry
      found = hit
    }
  }
  found
}

proc write_schema_row(snapshot: cpage.Snapshot, rowid: Int, kind: Str, name: Str, tbl_name: Str, root: Int, sql: Str?, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let sql_value = if sql == null {
    value.SqlNull
  } else {
    value.SqlText(bytes.from_text(sql ?? ""))
  }
  let encoded = record.encode([
    value.SqlText(bytes.from_text(kind)),
    value.SqlText(bytes.from_text(name)),
    value.SqlText(bytes.from_text(tbl_name)),
    value.SqlInt(root),
    sql_value,
  ])?
  table_write.insert(snapshot, 1, rowid, encoded, limits)
}

proc bump_cookie(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let current = space.read_header(snapshot)?
  let next_cookie = (current.schema_cookie + 1) % 4294967296
  space.set_schema_cookie(snapshot, next_cookie, limits)
}

proc unchanged_result(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  let loaded = catalog.load_catalog(snapshot, limits)?
  Ok(ChangeResult(snapshot: snapshot, schema: loaded.schema))
}

proc finish_change(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  let bumped = bump_cookie(snapshot, limits)?
  let loaded = catalog.load_catalog(bumped, limits)?
  Ok(ChangeResult(snapshot: bumped, schema: loaded.schema))
}

pure split_name(schema_name: Str?, name: Str) -> Str {
  if schema_name == null {
    name
  } else {
    (schema_name ?? "") + "." + name
  }
}

pure schema_is_main(schema_name: Str?) -> Bool {
  if schema_name == null {
    true
  } else {
    ascii_lower(schema_name ?? "") == "main"
  }
}

pure schema_is_temp(schema_name: Str?) -> Bool {
  if schema_name == null {
    false
  } else {
    let lower = ascii_lower(schema_name ?? "")
    lower == "temp" or lower == "temporary"
  }
}

proc scan_sequence_rowids(snapshot: cpage.Snapshot, root: Int, name: Str, cap: Int) -> Result[List[Int]] {
  var ids: List[Int] = []
  for item in tree_table.scan(snapshot, root, tree.Forward, null, cap) {
    let vals = match record.decode(item.record) {
      Ok(decoded) => decoded,
      Err(error) => { return Err(error) },
    }
    let matches = if vals.len() > 0 {
      match vals[0] {
        value.SqlText(data) => {
          match data.utf8() {
            Ok(text) => text == name,
            Err(_) => false,
          }
        },
        else => false,
      }
    } else {
      false
    }
    if matches {
      ids += [item.rowid]
    }
  }
  Ok(ids)
}

proc drop_table(snapshot: cpage.Snapshot, stmt: ast.DropObject, limits: transaction.Limits, foreign_keys: Bool, facts: relation.Facts, parameters: List[value.Value], explicit_transaction: Bool) -> Result[ChangeResult, failure.DbError] {
  let display = split_name(stmt.name.schema, stmt.name.name)
  let writable = space.open(snapshot)?
  let before = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  if !schema_is_main(stmt.name.schema) {
    if stmt.if_exists {
      return unchanged_result(snapshot, limits)
    }
    return Err(failure.DbError.Sql(message: "no such table: " + display))
  }
  let found = find_kind(entries, "table", stmt.name.name)
  if found == null {
    let view_found = find_kind(entries, "view", stmt.name.name)
    if view_found != null {
      let view_entry = view_found ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
      return Err(failure.DbError.Sql(message: "use DROP VIEW to delete view " + view_entry.name))
    }
    if stmt.if_exists {
      return unchanged_result(snapshot, limits)
    }
    return Err(failure.DbError.Sql(message: "no such table: " + display))
  }
  let entry = found ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
  let lower = ascii_lower(entry.name)
  if lower.starts_with("sqlite_") {
    return Err(failure.DbError.Sql(message: "table " + entry.name + " may not be dropped"))
  }
  match before.unsupported.get(lower) {
    Ok(object) => { return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message)) },
    Err(_) => {},
  }
  let table = match before.schema.tables.get(lower) {
    Ok(found_table) => found_table,
    Err(_) => { return Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: table {entry.name} is missing from the catalog")) },
  }
  if table.root_page == 0 {
    return Err(failure.DbError.Unsupported(feature: "virtual table", message: f"virtual table {table.name} is not supported"))
  }
  var doomed: List[Entry] = [entry]
  var index_rows: List[Entry] = []
  var trigger_rows: List[Entry] = []
  for item in entries {
    if item.kind == "index" and ascii_equal(item.tbl_name, entry.name) {
      doomed += [item]
      index_rows += [item]
    } else if item.kind == "trigger" and ascii_equal(item.tbl_name, entry.name) {
      doomed += [item]
      trigger_rows += [item]
    }
  }
  var effective = writable
  if foreign_keys and table_is_referenced(before, entry.name) {
    let cap = max_payload(limits)
    let doomed_rows = collect_table_rows_for_delete(writable, table, cap)?
    var changes: List[foreign_key.RowChange] = []
    for item in doomed_rows {
      changes += [foreign_key.deleted_change(table.name, item)]
    }
    var cleared = writable
    for row in index_rows {
      cleared = index_write.clear(cleared, row.root, limits)?
    }
    if table.body.without_rowid {
      cleared = index_write.clear(cleared, table.root_page, limits)?
    } else {
      cleared = table_write.clear(cleared, table.root_page, limits)?
    }
    let touch = foreign_key.StatementTouch(kind: foreign_key.TouchDelete, table: table.name, modified_columns: [], rowid_modified: false, multiwrite: changes.len() > 1)
    let enforced = match foreign_key.enforce_statement(writable, cleared, before, touch, changes, facts, parameters, limits, false, explicit_transaction) {
      Ok(found) => found,
      Err(error) => match error {
        foreign_key.FkEnforcementError.Rejected {cause, deferred_commit: ignored} => { return Err(cause) },
      },
    }
    effective = enforced.snapshot
  }
  var current = effective
  for row in index_rows {
    current = index_write.clear(current, row.root, limits)?
    current = space.free(current, row.root, limits)?
  }
  if table.body.without_rowid {
    current = index_write.clear(current, table.root_page, limits)?
  } else {
    current = table_write.clear(current, table.root_page, limits)?
  }
  current = space.free(current, table.root_page, limits)?
  match before.schema.tables.get("sqlite_sequence") {
    Ok(sequence) => {
      let cap = max_payload(limits)
      let ids = match scan_sequence_rowids(current, sequence.root_page, entry.name, cap) {
        Ok(found_ids) => found_ids,
        Err(error) => { return Err(to_db_error(error)) },
      }
      for rid in ids {
        current = table_write.delete(current, sequence.root_page, rid, limits)?
      }
    },
    Err(_) => {},
  }
  for row in doomed {
    current = table_write.delete(current, 1, row.rowid, limits)?
  }
  finish_change(current, limits)
}

proc drop_index(snapshot: cpage.Snapshot, stmt: ast.DropObject, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  let display = split_name(stmt.name.schema, stmt.name.name)
  let writable = space.open(snapshot)?
  let _ = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  if !schema_is_main(stmt.name.schema) {
    if stmt.if_exists {
      return unchanged_result(snapshot, limits)
    }
    return Err(failure.DbError.Sql(message: "no such index: " + display))
  }
  let found = find_kind(entries, "index", stmt.name.name)
  if found == null {
    if stmt.if_exists {
      return unchanged_result(snapshot, limits)
    }
    return Err(failure.DbError.Sql(message: "no such index: " + display))
  }
  let entry = found ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
  if entry.sql == null {
    return Err(failure.DbError.Sql(message: "index associated with UNIQUE or PRIMARY KEY constraint cannot be dropped"))
  }
  var current = index_write.clear(writable, entry.root, limits)?
  current = space.free(current, entry.root, limits)?
  current = table_write.delete(current, 1, entry.rowid, limits)?
  finish_change(current, limits)
}

proc drop_view(snapshot: cpage.Snapshot, stmt: ast.DropObject, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  let display = split_name(stmt.name.schema, stmt.name.name)
  let writable = space.open(snapshot)?
  let _ = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  if !schema_is_main(stmt.name.schema) {
    if stmt.if_exists {
      return unchanged_result(snapshot, limits)
    }
    return Err(failure.DbError.Sql(message: "no such view: " + display))
  }
  let found = find_kind(entries, "view", stmt.name.name)
  if found == null {
    let as_table = find_kind(entries, "table", stmt.name.name)
    if as_table != null {
      let hit = as_table ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
      return Err(failure.DbError.Sql(message: "use DROP TABLE to delete table " + hit.name))
    }
    if stmt.if_exists {
      return unchanged_result(snapshot, limits)
    }
    return Err(failure.DbError.Sql(message: "no such view: " + display))
  }
  let entry = found ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
  var doomed: List[Entry] = [entry]
  for item in entries {
    if item.kind == "trigger" and ascii_equal(item.tbl_name, entry.name) {
      doomed += [item]
    }
  }
  var current = writable
  for row in doomed {
    current = table_write.delete(current, 1, row.rowid, limits)?
  }
  finish_change(current, limits)
}

proc drop_trigger(snapshot: cpage.Snapshot, stmt: ast.DropObject, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  let display = split_name(stmt.name.schema, stmt.name.name)
  let writable = space.open(snapshot)?
  let _ = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  if !schema_is_main(stmt.name.schema) {
    if stmt.if_exists {
      return unchanged_result(snapshot, limits)
    }
    return Err(failure.DbError.Sql(message: "no such trigger: " + display))
  }
  let found = find_kind(entries, "trigger", stmt.name.name)
  if found == null {
    if stmt.if_exists {
      return unchanged_result(snapshot, limits)
    }
    return Err(failure.DbError.Sql(message: "no such trigger: " + display))
  }
  let entry = found ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
  let current = table_write.delete(writable, 1, entry.rowid, limits)?
  finish_change(current, limits)
}

proc run_drop(snapshot: cpage.Snapshot, stmt: ast.DropObject, limits: transaction.Limits, foreign_keys: Bool, facts: relation.Facts, parameters: List[value.Value], explicit_transaction: Bool) -> Result[ChangeResult, failure.DbError] {
  match stmt.kind {
    ast.TableObject => drop_table(snapshot, stmt, limits, foreign_keys, facts, parameters, explicit_transaction),
    ast.IndexObject => drop_index(snapshot, stmt, limits),
    ast.ViewObject => drop_view(snapshot, stmt, limits),
    ast.TriggerObject => drop_trigger(snapshot, stmt, limits),
  }
}

## Applies one parsed DROP or ALTER statement to a snapshot and returns the next snapshot and the loaded schema. Temporary objects, virtual tables and unsupported schema objects fail with Unsupported before any change.
export proc change(snapshot: cpage.Snapshot, parsed: ast.Parsed, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  change_checked(snapshot, parsed, limits, false, empty_facts(), [], false)
}

## Applies one parsed DROP or ALTER statement with the connection's foreign key setting, facts and parameters so DROP TABLE runs SQLite's foreign key deletes and actions.
export proc change_checked(snapshot: cpage.Snapshot, parsed: ast.Parsed, limits: transaction.Limits, foreign_keys: Bool, facts: relation.Facts, parameters: List[value.Value], explicit_transaction: Bool) -> Result[ChangeResult, failure.DbError] {
  match parsed.statement {
    ast.Drop(stmt) => run_drop(snapshot, stmt, limits, foreign_keys, facts, parameters, explicit_transaction),
    ast.Alter(stmt) => alter_table(snapshot, parsed, stmt, limits),
    else => Err(failure.DbError.Misuse(message: "change expects a DROP or ALTER statement")),
  }
}

type TokList = {items: List[token.Tok], text: Str}
type TableLayout = {name_index: Int, open_index: Int, close_index: Int, segments: List[Segment]}
type Segment = {first: Int, last: Int, comma_after: Int}

pure make_tokens(text: Str) -> TokList {
  var items: List[token.Tok] = []
  for tok in token.tokenize(text) {
    match tok.kind {
      token.Eof => {},
      else => { items += [tok] },
    }
  }
  TokList(items: items, text: text)
}

pure tok_at(ts: TokList, index: Int) -> token.Tok {
  if index < 0 or index >= ts.items.len() {
    let n = ts.text.byte_len()
    token.Tok(kind: token.Eof, start: n, end: n, text: "")
  } else {
    ts.items[index]
  }
}

pure is_op_at(ts: TokList, index: Int, text: Str) -> Bool {
  let tok = tok_at(ts, index)
  match tok.kind {
    token.Op => tok.text == text,
    else => false,
  }
}

pure is_word_at(ts: TokList, index: Int, word: Str) -> Bool {
  token.is_keyword(tok_at(ts, index), word)
}

pure ident_text(tok: token.Tok) -> Str? {
  match tok.kind {
    token.Word => tok.text,
    token.Quoted(_, decoded) => decoded,
    else => null,
  }
}

pure ident_fold(tok: token.Tok) -> Str? {
  let maybe = ident_text(tok)
  if maybe == null {
    null
  } else {
    ascii_lower(maybe ?? "")
  }
}

pure is_ident_tok(tok: token.Tok) -> Bool {
  match tok.kind {
    token.Word => true,
    token.Quoted(_, _) => true,
    else => false,
  }
}

pure is_name_tok(tok: token.Tok) -> Bool {
  match tok.kind {
    token.Word => true,
    token.Quoted(_, _) => true,
    token.StringLit(_) => true,
    else => false,
  }
}

pure name_tok_text(tok: token.Tok) -> Str? {
  match tok.kind {
    token.Word => tok.text,
    token.Quoted(_, decoded) => decoded,
    token.StringLit(decoded) => decoded,
    else => null,
  }
}

pure name_tok_fold(tok: token.Tok) -> Str? {
  let maybe = name_tok_text(tok)
  if maybe == null {
    null
  } else {
    ascii_lower(maybe ?? "")
  }
}

pure quote_ident(name: Str) -> Str {
  "\"" + name.replace("\"", with: "\"\"") + "\""
}

pure apply_edits(ts: TokList, edits: Map[Str]) -> Str {
  var parts: List[Str] = []
  var cursor = 0
  for tok in ts.items {
    let key = f"{tok.start}"
    match edits.get(key) {
      Ok(replacement) => {
        if tok.start > cursor {
          parts += [ts.text.byte_slice(offset: cursor, length: tok.start - cursor)]
        }
        parts += [replacement]
        cursor = tok.end
      },
      Err(_) => {},
    }
  }
  if cursor < ts.text.byte_len() {
    parts += [ts.text.byte_slice(offset: cursor, length: ts.text.byte_len() - cursor)]
  }
  parts.join("")
}

pure matching_close(ts: TokList, open_index: Int) -> Int {
  var depth = 0
  var i = open_index
  let eof = ts.items.len()
  while i < eof {
    let tok = ts.items[i]
    match tok.kind {
      token.Op => {
        if tok.text == "(" {
          depth += 1
        } else if tok.text == ")" {
          depth -= 1
          if depth == 0 {
            return i
          }
        }
      },
      else => {},
    }
    i += 1
  }
  ts.items.len()
}

pure is_table_constraint_start(tok: token.Tok) -> Bool {
  token.is_keyword(tok, "constraint") or token.is_keyword(tok, "primary") or token.is_keyword(tok, "unique") or token.is_keyword(tok, "check") or token.is_keyword(tok, "foreign")
}

proc table_layout(ts: TokList) -> Result[TableLayout, failure.DbError] {
  var i = 0
  if !is_word_at(ts, i, "create") {
    return Err(failure.DbError.Misuse(message: "stored table SQL does not start with CREATE"))
  }
  i += 1
  if is_word_at(ts, i, "temp") or is_word_at(ts, i, "temporary") {
    i += 1
  }
  if !is_word_at(ts, i, "table") {
    return Err(failure.DbError.Misuse(message: "stored table SQL does not name TABLE"))
  }
  i += 1
  if is_word_at(ts, i, "if") and is_word_at(ts, i + 1, "not") and is_word_at(ts, i + 2, "exists") {
    i += 3
  }
  if is_name_tok(tok_at(ts, i)) and is_op_at(ts, i + 1, ".") {
    i += 2
  }
  let name_index = i
  if !is_name_tok(tok_at(ts, name_index)) {
    return Err(failure.DbError.Misuse(message: "stored table SQL has no table name"))
  }
  i += 1
  if !is_op_at(ts, i, "(") {
    return Err(failure.DbError.Unsupported(feature: "create table as select", message: "table without a column list is not supported"))
  }
  let open_index = i
  let close_index = matching_close(ts, open_index)
  if close_index >= ts.items.len() {
    return Err(failure.DbError.Misuse(message: "stored table SQL has an unclosed column list"))
  }
  var segments: List[Segment] = []
  var seg_first = open_index + 1
  var depth = 0
  var p = open_index + 1
  var finished = false
  while p < close_index and !finished {
    let tok = tok_at(ts, p)
    var is_comma = false
    match tok.kind {
      token.Op => {
        if tok.text == "(" {
          depth += 1
        } else if tok.text == ")" {
          if depth > 0 {
            depth -= 1
          }
        } else if tok.text == "," and depth == 0 {
          is_comma = true
        }
      },
      else => {},
    }
    if is_comma {
      if seg_first <= p - 1 {
        segments += [Segment(first: seg_first, last: p - 1, comma_after: p)]
      }
      seg_first = p + 1
    }
    p += 1
  }
  if seg_first <= close_index - 1 {
    segments += [Segment(first: seg_first, last: close_index - 1, comma_after: -1)]
  }
  Ok(TableLayout(name_index: name_index, open_index: open_index, close_index: close_index, segments: segments))
}


enum RewriteOp { RenameTableOp, RenameColumnOp, DropCheckOp }

type Source = {table_key: Str, alias_key: Str, has_alias: Bool, known: Bool, pseudo: Bool}
type Scope = {sources: List[Source], natural: Bool}

type EditCtx = {
  op: RewriteOp,
  old_key: Str,
  target_table: Str,
  new_text: Str,
  quoted_text: Str,
  catalog: catalog.Catalog,
  edits: Map[Str],
  hit: Bool,
  hit_start: Int,
  hit_display: Str,
  fk_hit: Bool,
  fk_hit_start: Int,
  fk_display: Str,
  using_error: Str,
  using_error_start: Int,
}

pure new_ctx(op: RewriteOp, old_key: Str, target_table: Str, new_text: Str, cat: catalog.Catalog) -> EditCtx {
  let quoted = if new_text.starts_with("\"") { new_text } else { quote_ident(new_text) }
  EditCtx(op: op, old_key: old_key, target_table: target_table, new_text: new_text, quoted_text: quoted, catalog: cat, edits: {}, hit: false, hit_start: -1, hit_display: "", fk_hit: false, fk_hit_start: -1, fk_display: "", using_error: "", using_error_start: -1)
}

pure with_edit(ctx: EditCtx, tok: token.Tok, replacement: Str) -> EditCtx {
  var next = ctx
  var edits = ctx.edits
  edits[f"{tok.start}"] = replacement
  next.edits = edits
  next
}

pure replacement_for(ctx: EditCtx, tok: token.Tok) -> Str {
  if ctx.op != RenameColumnOp {
    return ctx.new_text
  }
  if ctx.new_text == ctx.quoted_text {
    return ctx.new_text
  }
  match tok.kind {
    token.Quoted(_, _) => ctx.quoted_text,
    token.StringLit(_) => ctx.quoted_text,
    else => ctx.new_text,
  }
}

pure record_hit(ctx: EditCtx, start: Int, display: Str) -> EditCtx {
  if ctx.hit and ctx.hit_start >= 0 and ctx.hit_start <= start {
    return ctx
  }
  var next = ctx
  next.hit = true
  next.hit_start = start
  next.hit_display = display
  next
}

pure record_fk_hit(ctx: EditCtx, start: Int, display: Str) -> EditCtx {
  if ctx.fk_hit and ctx.fk_hit_start >= 0 and ctx.fk_hit_start <= start {
    return ctx
  }
  var next = ctx
  next.fk_hit = true
  next.fk_hit_start = start
  next.fk_display = display
  next
}

pure record_using_error(ctx: EditCtx, start: Int, message: Str) -> EditCtx {
  if ctx.using_error != "" and ctx.using_error_start >= 0 and ctx.using_error_start <= start {
    return ctx
  }
  var next = ctx
  next.using_error = message
  next.using_error_start = start
  next
}

pure has_cte(ctes: List[Str], folded: Str) -> Bool {
  for item in ctes {
    if item == folded {
      return true
    }
  }
  false
}

pure table_has_column_named(table: schema.Table, folded: Str) -> Bool {
  for col in table.columns {
    if ascii_lower(col.definition.name) == folded {
      return true
    }
  }
  false
}

pure source_has_column(ctx: EditCtx, src: Source, folded: Str) -> Bool {
  if !src.known {
    return false
  }
  if src.table_key == ctx.target_table and folded == ctx.old_key {
    if ctx.op == RenameColumnOp or ctx.op == DropCheckOp {
      return true
    }
  }
  match ctx.catalog.schema.tables.get(src.table_key) {
    Ok(table) => table_has_column_named(table, folded),
    Err(_) => false,
  }
}

pure source_matches_qualifier(src: Source, folded: Str) -> Bool {
  if src.has_alias {
    src.alias_key == folded
  } else {
    src.table_key == folded
  }
}

pure resolve_qualifier(scopes: List[Scope], folded: Str) -> Source? {
  var idx = scopes.len() - 1
  while idx >= 0 {
    let frame = scopes[idx]
    for src in frame.sources {
      if source_matches_qualifier(src, folded) {
        let hit: Source? = src
        return hit
      }
    }
    idx -= 1
  }
  null
}

enum Unqualified { TargetHit, OtherHit, NoHit }

pure resolve_unqualified(ctx: EditCtx, scopes: List[Scope], folded: Str) -> Unqualified {
  var idx = scopes.len() - 1
  while idx >= 0 {
    let frame = scopes[idx]
    var target_hits = 0
    var other_hits = 0
    var unknown = 0
    for src in frame.sources {
      if src.pseudo {
        continue
      }
      if source_has_column(ctx, src, folded) {
        if src.known and src.table_key == ctx.target_table {
          target_hits += 1
        } else {
          other_hits += 1
        }
      } else if !src.known {
        unknown += 1
      }
    }
    if target_hits > 0 {
      if other_hits > 0 {
        if frame.natural {
          return TargetHit
        }
        return OtherHit
      }
      if unknown > 0 {
        return TargetHit
      }
      return TargetHit
    }
    if other_hits > 0 or unknown > 0 {
      return OtherHit
    }
    idx -= 1
  }
  NoHit
}

pure scope_of(sources: List[Source]) -> Scope {
  Scope(sources: sources, natural: false)
}

pure source_for_table(cat: catalog.Catalog, folded_table: Str, alias_key: Str, has_alias: Bool, known: Bool) -> Source {
  Source(table_key: folded_table, alias_key: alias_key, has_alias: has_alias, known: known, pseudo: false)
}

type RefScan = {ctx: EditCtx, pos: Int}

proc scan_references(ctx: EditCtx, ts: TokList, start: Int, limit: Int) -> RefScan {
  var p = start + 1
  if is_name_tok(tok_at(ts, p)) and is_op_at(ts, p + 1, ".") {
    p += 2
  }
  let table_tok = tok_at(ts, p)
  let table_folded = name_tok_fold(table_tok) ?? ""
  var next_ctx = ctx
  if ctx.op == RenameTableOp and table_folded == ctx.old_key and p <= limit {
    next_ctx = with_edit(next_ctx, table_tok, replacement_for(ctx, table_tok))
  }
  p += 1
  if is_op_at(ts, p, "(") and p <= limit {
    let close = matching_close(ts, p)
    if ctx.op == RenameColumnOp and table_folded == ctx.target_table {
      var q = p + 1
      while q < close and q <= limit {
        let item = tok_at(ts, q)
        if is_ident_tok(item) {
          let folded_item = ident_fold(item)
          if folded_item == null {
            q += 1
          } else if (folded_item ?? "") == ctx.old_key {
            next_ctx = with_edit(next_ctx, item, replacement_for(ctx, item))
            q += 1
          } else {
            q += 1
          }
        } else {
          q += 1
        }
      }
    }
    p = close + 1
  }
  var go = true
  while go and p <= limit {
    let tok = tok_at(ts, p)
    if is_word_at(ts, p, "on") {
      p += 1
      if is_word_at(ts, p, "delete") or is_word_at(ts, p, "update") {
        p += 1
      }
      if is_word_at(ts, p, "no") {
        p += 2
      } else if is_word_at(ts, p, "set") {
        p += 2
      } else if is_word_at(ts, p, "restrict") or is_word_at(ts, p, "cascade") {
        p += 1
      } else if is_word_at(ts, p, "null") or is_word_at(ts, p, "default") {
        p += 1
      } else {
        go = false
      }
    } else if is_word_at(ts, p, "match") {
      p += 2
    } else if is_word_at(ts, p, "not") and is_word_at(ts, p + 1, "deferrable") {
      p += 2
      if is_word_at(ts, p, "initially") {
        p += 2
      }
    } else if is_word_at(ts, p, "deferrable") {
      p += 1
      if is_word_at(ts, p, "initially") {
        p += 2
      }
    } else {
      go = false
    }
    let _ = tok
  }
  RefScan(ctx: next_ctx, pos: p)
}

pure column_constraint_keyword(tok: token.Tok) -> Bool {
  token.is_keyword(tok, "constraint") or token.is_keyword(tok, "primary") or token.is_keyword(tok, "not") or token.is_keyword(tok, "null") or token.is_keyword(tok, "unique") or token.is_keyword(tok, "check") or token.is_keyword(tok, "default") or token.is_keyword(tok, "collate") or token.is_keyword(tok, "references") or token.is_keyword(tok, "generated") or token.is_keyword(tok, "as")
}

pure word_fold(tok: token.Tok) -> Str {
  match tok.kind {
    token.Word => token.fold(tok.text),
    else => "",
  }
}

pure expr_keyword_word(word: Str) -> Bool {
  let w = ascii_lower(word)
  w in ["select", "from", "where", "group", "by", "having", "order", "limit", "offset", "union", "intersect", "except", "all", "and", "or", "not", "is", "null", "isnull", "notnull", "in", "between", "like", "glob", "regexp", "match", "escape", "case", "when", "then", "else", "end", "as", "cast", "collate", "distinct", "exists", "true", "false", "filter", "over", "partition", "range", "rows", "groups", "preceding", "following", "current", "unbounded", "exclude", "ties", "others", "nulls", "first", "last", "asc", "desc", "current_date", "current_time", "current_timestamp", "raise", "ignore", "rollback", "abort", "fail", "recursive", "with", "materialized", "window", "values", "update", "set", "delete", "insert", "into", "join", "left", "right", "full", "inner", "cross", "outer", "natural", "using", "on", "indexed"]
}

pure is_expr_keyword(tok: token.Tok) -> Bool {
  match tok.kind {
    token.Word => expr_keyword_word(tok.text),
    else => false,
  }
}

pure from_keyword(tok: token.Tok) -> Bool {
  match tok.kind {
    token.Word => token.fold(tok.text) in ["join", "left", "right", "full", "inner", "cross", "outer", "natural", "on", "using", "indexed", "not", "where", "group", "having", "order", "limit", "window", "union", "intersect", "except", "as", "offset"]
    else => false,
  }
}

type ChainResult = {ctx: EditCtx, next: Int}

proc scan_chain(state: EditCtx, scopes: List[Scope], ts: TokList, start: Int, end: Int) -> ChainResult {
  var parts: List[Int] = [start]
  var j = start
  var is_star = false
  var keep = true
  while keep and j + 1 < end and is_op_at(ts, j + 1, ".") {
    if is_op_at(ts, j + 2, "*") {
      is_star = true
      j = j + 2
      keep = false
    } else if is_ident_tok(tok_at(ts, j + 2)) {
      parts += [j + 2]
      j += 2
    } else {
      j += 1
      keep = false
    }
  }
  var next_state = state
  let n = parts.len()
  if state.op == RenameTableOp {
    if is_star and n == 1 {
      let qual = tok_at(ts, parts[0])
      let folded = ident_fold(qual) ?? ""
      let resolved = resolve_qualifier(scopes, folded)
      if resolved != null {
        let src = resolved ?? Source(table_key: "", alias_key: "", has_alias: false, known: false, pseudo: false)
        if !src.has_alias and !src.pseudo and src.table_key == state.target_table {
          next_state = with_edit(next_state, qual, replacement_for(state, qual))
        }
      }
    } else if !is_star {
      if n == 2 {
        let qual = tok_at(ts, parts[0])
        let folded = ident_fold(qual) ?? ""
        let resolved = resolve_qualifier(scopes, folded)
        if resolved != null {
          let src = resolved ?? Source(table_key: "", alias_key: "", has_alias: false, known: false, pseudo: false)
          if !src.has_alias and !src.pseudo and src.table_key == state.target_table {
            next_state = with_edit(next_state, qual, replacement_for(state, qual))
          }
        }
      } else if n >= 3 {
        let table_tok = tok_at(ts, parts[n - 2])
        let folded = ident_fold(table_tok) ?? ""
        if folded == state.old_key {
          next_state = with_edit(next_state, table_tok, replacement_for(state, table_tok))
        }
      }
    }
  } else if !is_star and n >= 2 {
    let col_tok = tok_at(ts, parts[n - 1])
    let col_folded = ident_fold(col_tok) ?? ""
    if col_folded == state.old_key {
      let qual_tok = tok_at(ts, parts[n - 2])
      let qual_folded = ident_fold(qual_tok) ?? ""
      let resolved = resolve_qualifier(scopes, qual_folded)
      var is_target = false
      if resolved != null {
        let src = resolved ?? Source(table_key: "", alias_key: "", has_alias: false, known: false, pseudo: false)
        if src.known and src.table_key == state.target_table {
          is_target = true
        }
      } else if n >= 3 and qual_folded == state.target_table {
        is_target = true
      }
      if is_target {
        if state.op == RenameColumnOp {
          next_state = with_edit(next_state, col_tok, replacement_for(state, col_tok))
        } else if state.op == DropCheckOp {
          next_state = record_hit(next_state, col_tok.start, qual_tok.text + "." + col_tok.text)
        }
      }
    }
  }
  ChainResult(ctx: next_state, next: j + 1)
}

proc scan_expr(state: EditCtx, scopes: List[Scope], aliases: Map[Bool], ctes: List[Str], ts: TokList, start: Int, end: Int) -> EditCtx {
  var current = state
  var i = start
  while i < end {
    let tok = tok_at(ts, i)
    match tok.kind {
      token.Word => {
        let folded = token.fold(tok.text)
        if folded == "collate" {
          i += 2
        } else if folded == "over" {
          if is_op_at(ts, i + 1, "(") {
            i += 1
          } else {
            i += 2
          }
        } else if folded == "as" {
          i += 2
        } else if folded == "cast" and is_op_at(ts, i + 1, "(") {
          let close = matching_close(ts, i + 1)
          var depth = 0
          var as_pos = -1
          var q = i + 2
          while q < close and as_pos < 0 {
            let inner = tok_at(ts, q)
            match inner.kind {
              token.Op => {
                if inner.text == "(" {
                  depth += 1
                } else if inner.text == ")" and depth > 0 {
                  depth -= 1
                }
              },
              token.Word => {
                if depth == 0 and token.is_keyword(inner, "as") {
                  as_pos = q
                }
              },
              else => {},
            }
            q += 1
          }
          if as_pos >= 0 {
            current = scan_expr(current, scopes, aliases, ctes, ts, i + 2, as_pos)
          }
          i = close + 1
        } else if expr_keyword_word(folded) {
          i += 1
        } else if is_op_at(ts, i + 1, "(") {
          i += 1
        } else if is_op_at(ts, i + 1, ".") {
          let chained = scan_chain(current, scopes, ts, i, end)
          current = chained.ctx
          i = chained.next
        } else {
          if folded == current.old_key and (current.op == RenameColumnOp or current.op == DropCheckOp) {
            let alias_hit = match aliases.get(folded) { Ok(_) => true, Err(_) => false }
            if !alias_hit {
              match resolve_unqualified(current, scopes, folded) {
                TargetHit => {
                  if current.op == RenameColumnOp {
                    current = with_edit(current, tok, replacement_for(current, tok))
                  } else {
                    current = record_hit(current, tok.start, tok.text)
                  }
                },
                else => {},
              }
            }
          }
          i += 1
        }
      },
      token.Quoted(_, _) => {
        if is_op_at(ts, i + 1, "(") {
          i += 1
        } else if is_op_at(ts, i + 1, ".") {
          let chained = scan_chain(current, scopes, ts, i, end)
          current = chained.ctx
          i = chained.next
        } else {
          let folded = ident_fold(tok) ?? ""
          if folded == current.old_key and (current.op == RenameColumnOp or current.op == DropCheckOp) {
            let alias_hit = match aliases.get(folded) { Ok(_) => true, Err(_) => false }
            if !alias_hit {
              match resolve_unqualified(current, scopes, folded) {
                TargetHit => {
                  if current.op == RenameColumnOp {
                    current = with_edit(current, tok, replacement_for(current, tok))
                  } else {
                    current = record_hit(current, tok.start, tok.text)
                  }
                },
                else => {},
              }
            }
          }
          i += 1
        }
      },
      token.Op => {
        if tok.text == "(" {
          let close = matching_close(ts, i)
          let bound = if close < end { close } else { end }
          let first = tok_at(ts, i + 1)
          var subquery = false
          match first.kind {
            token.Word => {
              subquery = token.is_keyword(first, "select") or token.is_keyword(first, "with") or token.is_keyword(first, "values")
            },
            else => {},
          }
          if subquery {
            current = scan_select(current, scopes, ctes, ts, i + 1, bound)
          } else {
            current = scan_expr(current, scopes, aliases, ctes, ts, i + 1, bound)
          }
          i = bound + 1
        } else {
          i += 1
        }
      },
      else => { i += 1 },
    }
  }
  current
}

type OutputScan = {ctx: EditCtx, aliases: Map[Bool]}

pure bare_alias_ok(tok: token.Tok, prev: token.Tok) -> Bool {
  let tok_is_ident = is_ident_tok(tok)
  if !tok_is_ident {
    return false
  }
  match tok.kind {
    token.Word => if expr_keyword_word(tok.text) { return false },
    else => {},
  }
  match prev.kind {
    token.Op => prev.text == ")",
    token.Word => {
      let folded = token.fold(prev.text)
      if folded in ["collate", "as", "and", "or", "not", "is", "in", "between", "like", "glob", "regexp", "match", "escape", "case", "when", "then", "else", "cast", "distinct", "all", "select", "from", "where", "group", "having", "order", "limit", "union", "intersect", "except", "exists", "over", "filter", "nulls", "by", "partition"] {
        false
      } else {
        true
      }
    },
    else => true,
  }
}

proc scan_output_list(state: EditCtx, scopes: List[Scope], ctes: List[Str], ts: TokList, start: Int, end: Int) -> OutputScan {
  var current = state
  var aliases: Map[Bool] = {}
  var seg_start = start
  var depth = 0
  var items: List[List[Int]] = []
  var p = start
  while p < end {
    let tok = tok_at(ts, p)
    match tok.kind {
      token.Op => {
        if tok.text == "(" {
          depth += 1
        } else if tok.text == ")" and depth > 0 {
          depth -= 1
        } else if tok.text == "," and depth == 0 {
          if seg_start <= p - 1 {
            items += [[seg_start, p]]
          }
          seg_start = p + 1
        }
      },
      else => {},
    }
    p += 1
  }
  if seg_start <= end - 1 {
    items += [[seg_start, end]]
  }
  for item in items {
    let a = item[0]
    let b = item[1]
    var expr_end = b
    var alias_found = false
    var alias_name = ""
    var as_pos = -1
    var depth2 = 0
    var q = a
    while q < b {
      let tok = tok_at(ts, q)
      match tok.kind {
        token.Op => {
          if tok.text == "(" {
            depth2 += 1
          } else if tok.text == ")" and depth2 > 0 {
            depth2 -= 1
          }
        },
        token.Word => {
          if depth2 == 0 and as_pos < 0 and token.is_keyword(tok, "as") {
            as_pos = q
          }
        },
        else => {},
      }
      q += 1
    }
    if as_pos >= 0 and as_pos + 1 < b {
      let alias_tok = tok_at(ts, as_pos + 1)
      let maybe = ident_text(alias_tok)
      if maybe != null {
        alias_found = true
        alias_name = ascii_lower(maybe ?? "")
        expr_end = as_pos
      }
    } else if b - a >= 2 {
      let last_tok = tok_at(ts, b - 1)
      let prev_tok = tok_at(ts, b - 2)
      if bare_alias_ok(last_tok, prev_tok) {
        let maybe = ident_text(last_tok)
        if maybe != null {
          alias_found = true
          alias_name = ascii_lower(maybe ?? "")
          expr_end = b - 1
        }
      }
    }
    if alias_found {
      var next_aliases = aliases
      next_aliases[alias_name] = true
      aliases = next_aliases
    }
    if expr_end > a {
      if !(expr_end == a + 1 and is_op_at(ts, a, "*")) {
        current = scan_expr(current, scopes, {}, ctes, ts, a, expr_end)
      }
    }
  }
  OutputScan(ctx: current, aliases: aliases)
}

type FromScan = {ctx: EditCtx, sources: List[Source], natural: Bool}

pure find_on_end(ts: TokList, start: Int, end: Int) -> Int {
  var depth = 0
  var i = start
  while i < end {
    let tok = tok_at(ts, i)
    match tok.kind {
      token.Op => {
        if tok.text == "(" {
          depth += 1
        } else if tok.text == ")" and depth > 0 {
          depth -= 1
        } else if tok.text == "," and depth == 0 {
          return i
        }
      },
      token.Word => {
        if depth == 0 {
          if token.is_keyword(tok, "join") or token.is_keyword(tok, "natural") or token.is_keyword(tok, "cross") {
            return i
          }
          if (token.is_keyword(tok, "left") or token.is_keyword(tok, "right") or token.is_keyword(tok, "full") or token.is_keyword(tok, "inner") or token.is_keyword(tok, "outer")) and !is_op_at(ts, i + 1, "(") {
            return i
          }
        }
      },
      else => {},
    }
    i += 1
  }
  end
}

pure alias_blocker(tok: token.Tok) -> Bool {
  if from_keyword(tok) {
    return true
  }
  match tok.kind {
    token.Word => token.fold(tok.text) in ["values", "select", "from", "default", "returning", "set", "where", "group", "having", "order", "limit", "offset", "union", "intersect", "except", "window", "into", "begin", "when", "update", "delete", "insert", "do", "conflict", "on"]
    else => false,
  }
}

pure parse_source_alias(ts: TokList, pos: Int, end: Int) -> AliasScan {
  var p = pos
  var alias_key = ""
  var has_alias = false
  if p < end and is_word_at(ts, p, "as") {
    if p + 1 < end and is_ident_tok(tok_at(ts, p + 1)) {
      alias_key = ident_fold(tok_at(ts, p + 1)) ?? ""
      has_alias = true
      p += 2
    } else {
      p += 1
    }
  } else if p < end and is_ident_tok(tok_at(ts, p)) and !alias_blocker(tok_at(ts, p)) {
    alias_key = ident_fold(tok_at(ts, p)) ?? ""
    has_alias = true
    p += 1
  }
  AliasScan(alias_key: alias_key, has_alias: has_alias, pos: p)
}

type AliasScan = {alias_key: Str, has_alias: Bool, pos: Int}

proc scan_from(state: EditCtx, scopes: List[Scope], ctes: List[Str], ts: TokList, start: Int, end: Int) -> FromScan {
  var current = state
  var sources: List[Source] = []
  var natural = false
  var p = start
  while p < end {
    let tok = tok_at(ts, p)
    if is_op_at(ts, p, ",") {
      p += 1
      continue
    }
    if is_op_at(ts, p, "(") {
      let close = matching_close(ts, p)
      let bound = if close < end { close } else { end }
      let inner_first = tok_at(ts, p + 1)
      var is_subquery = false
      match inner_first.kind {
        token.Word => {
          is_subquery = token.is_keyword(inner_first, "select") or token.is_keyword(inner_first, "with") or token.is_keyword(inner_first, "values")
        },
        else => {},
      }
      if is_subquery {
        current = scan_select(current, scopes, ctes, ts, p + 1, bound)
        let al = parse_source_alias(ts, bound + 1, end)
        sources += [Source(table_key: "", alias_key: al.alias_key, has_alias: al.has_alias, known: false, pseudo: false)]
        p = al.pos
      } else {
        let inner = scan_from(current, scopes, ctes, ts, p + 1, bound)
        current = inner.ctx
        for src in inner.sources {
          sources += [src]
        }
        if inner.natural {
          natural = true
        }
        let al = parse_source_alias(ts, bound + 1, end)
        p = al.pos
      }
      continue
    }
    if is_word_at(ts, p, "natural") {
      natural = true
      p += 1
      continue
    }
    if is_word_at(ts, p, "join") {
      p += 1
      continue
    }
    if is_word_at(ts, p, "left") or is_word_at(ts, p, "right") or is_word_at(ts, p, "full") or is_word_at(ts, p, "inner") or is_word_at(ts, p, "cross") or is_word_at(ts, p, "outer") {
      if !is_op_at(ts, p + 1, "(") {
        p += 1
        continue
      }
    }
    if is_word_at(ts, p, "on") {
      let on_end = find_on_end(ts, p + 1, end)
      let frame = Scope(sources: sources, natural: natural)
      var active: List[Scope] = scopes
      active += [frame]
      current = scan_expr(current, active, {}, ctes, ts, p + 1, on_end)
      p = on_end
      continue
    }
    if is_word_at(ts, p, "using") {
      if is_op_at(ts, p + 1, "(") {
        let close = matching_close(ts, p + 1)
        let bound = if close < end { close } else { end }
        if current.op == RenameColumnOp or current.op == DropCheckOp {
          var target_present = false
          for src in sources {
            if src.known and src.table_key == current.target_table {
              target_present = true
            }
          }
          if target_present {
            var q = p + 2
            while q < bound {
              let item = tok_at(ts, q)
              if is_ident_tok(item) {
                let folded_item = ident_fold(item) ?? ""
                if folded_item == current.old_key {
                  let shown = ident_text(item) ?? item.text
                  current = record_using_error(current, item.start, "cannot join using column " + shown + " - column not present in both tables")
                }
              }
              q += 1
            }
          }
        }
        p = bound + 1
      } else {
        p += 1
      }
      continue
    }
    if is_word_at(ts, p, "indexed") {
      p += 1
      if is_word_at(ts, p, "by") {
        p += 2
      }
      continue
    }
    if is_word_at(ts, p, "not") and is_word_at(ts, p + 1, "indexed") {
      p += 2
      continue
    }
    if is_name_tok(tok) {
      var table_index = p
      var next_p = p + 1
      if is_op_at(ts, p + 1, ".") and is_name_tok(tok_at(ts, p + 2)) {
        table_index = p + 2
        next_p = p + 3
      }
      let table_tok = tok_at(ts, table_index)
      let folded = name_tok_fold(table_tok) ?? ""
      let is_cte = has_cte(ctes, folded)
      if current.op == RenameTableOp and !is_cte and folded == current.old_key {
        current = with_edit(current, table_tok, replacement_for(current, table_tok))
      }
      var known = false
      if !is_cte {
        match current.catalog.schema.tables.get(folded) {
          Ok(_) => { known = true },
          Err(_) => {},
        }
      }
      let table_key = if is_cte { "" } else { folded }
      p = next_p
      let al = parse_source_alias(ts, p, end)
      sources += [Source(table_key: table_key, alias_key: al.alias_key, has_alias: al.has_alias, known: known, pseudo: false)]
      p = al.pos
      continue
    }
    p += 1
  }
  FromScan(ctx: current, sources: sources, natural: natural)
}

type Clauses = {from_idx: Int, where_idx: Int, group_idx: Int, having_idx: Int, window_idx: Int, order_idx: Int, limit_idx: Int}

pure no_clauses() -> Clauses {
  Clauses(from_idx: -1, where_idx: -1, group_idx: -1, having_idx: -1, window_idx: -1, order_idx: -1, limit_idx: -1)
}

pure find_clauses(ts: TokList, start: Int, end: Int) -> Clauses {
  var result = no_clauses()
  var depth = 0
  var q = start
  while q < end {
    let tok = tok_at(ts, q)
    match tok.kind {
      token.Op => {
        if tok.text == "(" {
          depth += 1
        } else if tok.text == ")" and depth > 0 {
          depth -= 1
        }
      },
      token.Word => {
        if depth == 0 {
          if result.from_idx < 0 and token.is_keyword(tok, "from") {
            result.from_idx = q
          } else if result.where_idx < 0 and token.is_keyword(tok, "where") {
            result.where_idx = q
          } else if result.group_idx < 0 and token.is_keyword(tok, "group") {
            result.group_idx = q
          } else if result.having_idx < 0 and token.is_keyword(tok, "having") {
            result.having_idx = q
          } else if result.window_idx < 0 and token.is_keyword(tok, "window") {
            result.window_idx = q
          } else if result.order_idx < 0 and token.is_keyword(tok, "order") {
            result.order_idx = q
          } else if result.limit_idx < 0 and token.is_keyword(tok, "limit") {
            result.limit_idx = q
          }
        }
      },
      else => {},
    }
    q += 1
  }
  result
}

pure clause_end_after(clause_pos: Int, c: Clauses, core_end: Int) -> Int {
  var best = core_end
  if c.from_idx > clause_pos and c.from_idx < best { best = c.from_idx }
  if c.where_idx > clause_pos and c.where_idx < best { best = c.where_idx }
  if c.group_idx > clause_pos and c.group_idx < best { best = c.group_idx }
  if c.having_idx > clause_pos and c.having_idx < best { best = c.having_idx }
  if c.window_idx > clause_pos and c.window_idx < best { best = c.window_idx }
  if c.order_idx > clause_pos and c.order_idx < best { best = c.order_idx }
  if c.limit_idx > clause_pos and c.limit_idx < best { best = c.limit_idx }
  best
}

pure output_end_after_select(c: Clauses, core_end: Int) -> Int {
  var best = core_end
  if c.from_idx >= 0 and c.from_idx < best { best = c.from_idx }
  if c.where_idx >= 0 and c.where_idx < best { best = c.where_idx }
  if c.group_idx >= 0 and c.group_idx < best { best = c.group_idx }
  if c.having_idx >= 0 and c.having_idx < best { best = c.having_idx }
  if c.window_idx >= 0 and c.window_idx < best { best = c.window_idx }
  if c.order_idx >= 0 and c.order_idx < best { best = c.order_idx }
  if c.limit_idx >= 0 and c.limit_idx < best { best = c.limit_idx }
  best
}

proc scan_window_clause(state: EditCtx, scopes: List[Scope], ctes: List[Str], ts: TokList, start: Int, end: Int) -> EditCtx {
  var current = state
  var p = start
  while p < end {
    if is_word_at(ts, p, "as") and is_op_at(ts, p + 1, "(") {
      let close = matching_close(ts, p + 1)
      let bound = if close < end { close } else { end }
      current = scan_expr(current, scopes, {}, ctes, ts, p + 2, bound)
      p = bound + 1
    } else {
      p += 1
    }
  }
  current
}

proc scan_select(state: EditCtx, scopes: List[Scope], ctes: List[Str], ts: TokList, start: Int, end: Int) -> EditCtx {
  var current = state
  var p = start
  var cte_names = ctes
  if is_op_at(ts, p, "(") {
    let close = matching_close(ts, p)
    let bound = if close < end { close } else { end }
    let inner = tok_at(ts, p + 1)
    var is_sub = false
    match inner.kind {
      token.Word => {
        is_sub = token.is_keyword(inner, "select") or token.is_keyword(inner, "with") or token.is_keyword(inner, "values")
      },
      else => {},
    }
    if is_sub {
      return scan_select(current, scopes, ctes, ts, p + 1, bound)
    }
  }
  if is_word_at(ts, p, "with") {
    p += 1
    if is_word_at(ts, p, "recursive") {
      p += 1
    }
    var more = true
    while more and p < end {
      let name_tok = tok_at(ts, p)
      let name_fold = ident_fold(name_tok) ?? ""
      cte_names += [name_fold]
      p += 1
      if is_op_at(ts, p, "(") {
        p = matching_close(ts, p) + 1
      }
      more = false
      if is_word_at(ts, p, "as") {
        p += 1
        if is_word_at(ts, p, "not") {
          p += 1
        }
        if is_word_at(ts, p, "materialized") {
          p += 1
        }
        if is_op_at(ts, p, "(") {
          let close = matching_close(ts, p)
          let bound = if close < end { close } else { end }
          current = scan_select(current, scopes, cte_names, ts, p + 1, bound)
          p = bound + 1
          if is_op_at(ts, p, ",") {
            p += 1
            more = true
          }
        }
      }
    }
  }
  var compound = true
  while compound and p < end {
    if is_word_at(ts, p, "select") {
      let select_pos = p
      var core_end = end
      var depth = 0
      var q = select_pos + 1
      var stop = false
      while q < end and !stop {
        let tok = tok_at(ts, q)
        match tok.kind {
          token.Op => {
            if tok.text == "(" {
              depth += 1
            } else if tok.text == ")" and depth > 0 {
              depth -= 1
            }
          },
          token.Word => {
            if depth == 0 and (token.is_keyword(tok, "union") or token.is_keyword(tok, "intersect") or token.is_keyword(tok, "except")) {
              core_end = q
              stop = true
            }
          },
          else => {},
        }
        q += 1
      }
      let clauses = find_clauses(ts, select_pos + 1, core_end)
      var frame_sources: List[Source] = []
      var frame_natural = false
      if clauses.from_idx >= 0 {
        let from_end = clause_end_after(clauses.from_idx, clauses, core_end)
        let scanned = scan_from(current, scopes, cte_names, ts, clauses.from_idx + 1, from_end)
        current = scanned.ctx
        frame_sources = scanned.sources
        frame_natural = scanned.natural
      }
      let frame = Scope(sources: frame_sources, natural: frame_natural)
      var inner_scopes: List[Scope] = scopes
      inner_scopes += [frame]
      var out_start = select_pos + 1
      if is_word_at(ts, out_start, "distinct") or is_word_at(ts, out_start, "all") {
        out_start += 1
      }
      let out_end = output_end_after_select(clauses, core_end)
      let out_scan = scan_output_list(current, inner_scopes, cte_names, ts, out_start, out_end)
      current = out_scan.ctx
      if clauses.where_idx >= 0 {
        let we = clause_end_after(clauses.where_idx, clauses, core_end)
        current = scan_expr(current, inner_scopes, {}, cte_names, ts, clauses.where_idx + 1, we)
      }
      if clauses.group_idx >= 0 {
        let ge = clause_end_after(clauses.group_idx, clauses, core_end)
        var gs = clauses.group_idx + 1
        if is_word_at(ts, gs, "by") {
          gs += 1
        }
        current = scan_expr(current, inner_scopes, {}, cte_names, ts, gs, ge)
      }
      if clauses.having_idx >= 0 {
        let he = clause_end_after(clauses.having_idx, clauses, core_end)
        current = scan_expr(current, inner_scopes, {}, cte_names, ts, clauses.having_idx + 1, he)
      }
      if clauses.window_idx >= 0 {
        let we = clause_end_after(clauses.window_idx, clauses, core_end)
        current = scan_window_clause(current, inner_scopes, cte_names, ts, clauses.window_idx + 1, we)
      }
      if clauses.order_idx >= 0 {
        let oe = clause_end_after(clauses.order_idx, clauses, core_end)
        var os = clauses.order_idx + 1
        if is_word_at(ts, os, "by") {
          os += 1
        }
        current = scan_expr(current, inner_scopes, out_scan.aliases, cte_names, ts, os, oe)
      }
      if clauses.limit_idx >= 0 {
        current = scan_expr(current, inner_scopes, {}, cte_names, ts, clauses.limit_idx + 1, core_end)
      }
      p = core_end
    } else if is_word_at(ts, p, "values") {
      var core_end = end
      var depth = 0
      var q = p + 1
      var stop = false
      while q < end and !stop {
        let tok = tok_at(ts, q)
        match tok.kind {
          token.Op => {
            if tok.text == "(" {
              depth += 1
            } else if tok.text == ")" and depth > 0 {
              depth -= 1
            }
          },
          token.Word => {
            if depth == 0 and (token.is_keyword(tok, "union") or token.is_keyword(tok, "intersect") or token.is_keyword(tok, "except")) {
              core_end = q
              stop = true
            }
          },
          else => {},
        }
        q += 1
      }
      current = scan_expr(current, scopes, {}, cte_names, ts, p + 1, core_end)
      p = core_end
    } else {
      p += 1
    }
    compound = false
    if p < end and (is_word_at(ts, p, "union") or is_word_at(ts, p, "intersect") or is_word_at(ts, p, "except")) {
      p += 1
      if is_word_at(ts, p, "all") or is_word_at(ts, p, "distinct") {
        p += 1
      }
      compound = true
    }
    if p >= end {
      compound = false
    }
  }
  current
}

proc scan_column_segment(state: EditCtx, ts: TokList, seg: Segment, is_target: Bool, table_folded: Str) -> EditCtx {
  var current = state
  let table_known = true
  let table_src = Source(table_key: table_folded, alias_key: "", has_alias: false, known: table_known, pseudo: false)
  let table_scope = Scope(sources: [table_src], natural: false)
  var scopes: List[Scope] = [table_scope]
  let last = seg.last
  if is_target and current.op == RenameColumnOp {
    let first = tok_at(ts, seg.first)
    let first_fold = ident_fold(first) ?? ""
    if first_fold == current.old_key {
      current = with_edit(current, first, replacement_for(current, first))
    }
  }
  var p = seg.first + 1
  var skipping_type = true
  while skipping_type and p <= last {
    let tok = tok_at(ts, p)
    if is_op_at(ts, p, "(") {
      let close = matching_close(ts, p)
      p = if close <= last { close + 1 } else { last + 1 }
    } else if match tok.kind { token.Word => column_constraint_keyword(tok), else => false } {
      skipping_type = false
    } else {
      p += 1
    }
  }
  while p <= last {
    let tok = tok_at(ts, p)
    let folded = word_fold(tok)
    if is_op_at(ts, p, "(") {
      let close = matching_close(ts, p)
      p = if close <= last { close + 1 } else { last + 1 }
    } else if folded == "check" {
      if is_op_at(ts, p + 1, "(") {
        let close = matching_close(ts, p + 1)
        let bound = if close <= last { close } else { last + 1 }
        if is_target and (current.op == RenameColumnOp or current.op == DropCheckOp) {
          current = scan_expr(current, scopes, {}, [], ts, p + 2, bound)
        }
        p = bound + 1
      } else {
        p += 1
      }
    } else if folded == "default" {
      p += 1
      if p <= last {
        if is_op_at(ts, p, "(") {
          let close = matching_close(ts, p)
          p = if close <= last { close + 1 } else { last + 1 }
        } else if is_op_at(ts, p, "+") or is_op_at(ts, p, "-") {
          p += 2
        } else {
          p += 1
        }
      }
    } else if folded == "collate" {
      p += 2
    } else if folded == "references" {
      let r = scan_references(current, ts, p, last)
      current = r.ctx
      p = r.pos
    } else if folded == "constraint" {
      p += 1
      if p <= last and is_ident_tok(tok_at(ts, p)) {
        p += 1
      }
    } else if folded == "generated" or folded == "as" {
      p = last + 1
    } else {
      let _ = tok
      p += 1
    }
  }
  current
}

proc scan_table_constraint_segment(state: EditCtx, ts: TokList, seg: Segment, is_target: Bool, table_folded: Str) -> EditCtx {
  var current = state
  let table_src = Source(table_key: table_folded, alias_key: "", has_alias: false, known: true, pseudo: false)
  let table_scope = Scope(sources: [table_src], natural: false)
  var scopes: List[Scope] = [table_scope]
  var p = seg.first
  let last = seg.last
  if is_word_at(ts, p, "constraint") {
    p += 2
  }
  if is_word_at(ts, p, "primary") or is_word_at(ts, p, "unique") {
    p += 1
    if is_word_at(ts, p, "key") {
      p += 1
    }
    if is_op_at(ts, p, "(") {
      let close = matching_close(ts, p)
      let bound = if close <= last { close } else { last + 1 }
      if is_target and (current.op == RenameColumnOp or current.op == DropCheckOp) {
        current = scan_expr(current, scopes, {}, [], ts, p + 1, bound)
      }
      p = bound + 1
    }
  } else if is_word_at(ts, p, "check") {
    p += 1
    if is_op_at(ts, p, "(") {
      let close = matching_close(ts, p)
      let bound = if close <= last { close } else { last + 1 }
      if is_target and (current.op == RenameColumnOp or current.op == DropCheckOp) {
        current = scan_expr(current, scopes, {}, [], ts, p + 1, bound)
      }
      p = bound + 1
    }
  } else if is_word_at(ts, p, "foreign") {
    p += 1
    if is_word_at(ts, p, "key") {
      p += 1
    }
    if is_op_at(ts, p, "(") {
      let close = matching_close(ts, p)
      let bound = if close <= last { close } else { last + 1 }
      if is_target and (current.op == RenameColumnOp or current.op == DropCheckOp) {
        var q = p + 1
        while q < bound {
          let tok = tok_at(ts, q)
          if is_ident_tok(tok) {
            let folded = ident_fold(tok) ?? ""
            if folded == current.old_key {
              if current.op == RenameColumnOp {
                current = with_edit(current, tok, replacement_for(current, tok))
              } else {
                let display = ident_text(tok) ?? tok.text
                current = record_fk_hit(current, tok.start, display)
              }
            }
          }
          q += 1
        }
      }
      p = bound + 1
    }
    if is_word_at(ts, p, "references") {
      let r = scan_references(current, ts, p, last)
      current = r.ctx
      p = r.pos
    }
  }
  let _ = p
  current
}

proc scan_create_table(state: EditCtx, ts: TokList, is_target: Bool) -> Result[EditCtx, failure.DbError] {
  let layout = table_layout(ts)?
  var current = state
  let name_tok = ts.items[layout.name_index]
  let table_folded = name_tok_fold(name_tok) ?? ""
  if is_target and current.op == RenameTableOp {
    current = with_edit(current, name_tok, replacement_for(current, name_tok))
  }
  for seg in layout.segments {
    let first = tok_at(ts, seg.first)
    let is_constraint = match first.kind {
      token.Word => is_table_constraint_start(first),
      else => false,
    }
    if is_constraint {
      current = scan_table_constraint_segment(current, ts, seg, is_target, table_folded)
    } else {
      current = scan_column_segment(current, ts, seg, is_target, table_folded)
    }
  }
  Ok(current)
}

proc scan_create_index(state: EditCtx, ts: TokList) -> EditCtx {
  var current = state
  let total = ts.items.len()
  var i = 0
  if is_word_at(ts, i, "create") {
    i += 1
  }
  if is_word_at(ts, i, "unique") {
    i += 1
  }
  if is_word_at(ts, i, "index") {
    i += 1
  }
  if is_word_at(ts, i, "if") and is_word_at(ts, i + 1, "not") and is_word_at(ts, i + 2, "exists") {
    i += 3
  }
  if is_ident_tok(tok_at(ts, i)) and is_op_at(ts, i + 1, ".") {
    i += 2
  }
  i += 1
  while i < total and !is_word_at(ts, i, "on") {
    i += 1
  }
  if i >= total {
    return current
  }
  i += 1
  if is_name_tok(tok_at(ts, i)) and is_op_at(ts, i + 1, ".") {
    i += 2
  }
  let table_tok = tok_at(ts, i)
  let table_folded = name_tok_fold(table_tok) ?? ""
  if current.op == RenameTableOp and table_folded == current.old_key {
    current = with_edit(current, table_tok, replacement_for(current, table_tok))
  }
  i += 1
  let known = match current.catalog.schema.tables.get(table_folded) { Ok(_) => true, Err(_) => table_folded == current.target_table }
  let table_src = Source(table_key: table_folded, alias_key: "", has_alias: false, known: known, pseudo: false)
  let table_scope = Scope(sources: [table_src], natural: false)
  var scopes: List[Scope] = [table_scope]
  if is_op_at(ts, i, "(") {
    let close = matching_close(ts, i)
    let bound = if close < total { close } else { total }
    current = scan_expr(current, scopes, {}, [], ts, i + 1, bound)
    i = bound + 1
  }
  if is_word_at(ts, i, "where") {
    current = scan_expr(current, scopes, {}, [], ts, i + 1, total)
  }
  current
}

proc scan_create_view(state: EditCtx, ts: TokList) -> EditCtx {
  let total = ts.items.len()
  var i = 0
  if is_word_at(ts, i, "create") {
    i += 1
  }
  if is_word_at(ts, i, "temp") or is_word_at(ts, i, "temporary") {
    i += 1
  }
  if is_word_at(ts, i, "view") {
    i += 1
  }
  if is_word_at(ts, i, "if") and is_word_at(ts, i + 1, "not") and is_word_at(ts, i + 2, "exists") {
    i += 3
  }
  if is_ident_tok(tok_at(ts, i)) and is_op_at(ts, i + 1, ".") {
    i += 2
  }
  i += 1
  if is_op_at(ts, i, "(") {
    i = matching_close(ts, i) + 1
  }
  while i < total and !is_word_at(ts, i, "as") {
    i += 1
  }
  if i >= total {
    return state
  }
  scan_select(state, [], [], ts, i + 1, total)
}

pure find_keyword_depth0(ts: TokList, start: Int, end: Int, word: Str) -> Int {
  var depth = 0
  var i = start
  while i < end {
    let tok = tok_at(ts, i)
    match tok.kind {
      token.Op => {
        if tok.text == "(" {
          depth += 1
        } else if tok.text == ")" and depth > 0 {
          depth -= 1
        }
      },
      token.Word => {
        if depth == 0 and token.is_keyword(tok, word) {
          return i
        }
      },
      else => {},
    }
    i += 1
  }
  -1
}

proc scan_trigger_body(state: EditCtx, base: List[Scope], ts: TokList, start: Int, end: Int) -> EditCtx {
  if start >= end {
    return state
  }
  var current = state
  let first = tok_at(ts, start)
  if is_word_at(ts, start, "select") or is_word_at(ts, start, "with") or is_word_at(ts, start, "values") or is_op_at(ts, start, "(") {
    return scan_select(current, base, [], ts, start, end)
  }
  if is_word_at(ts, start, "insert") {
    let into_idx = find_keyword_depth0(ts, start + 1, end, "into")
    if into_idx < 0 {
      return current
    }
    var p = into_idx + 1
    if is_ident_tok(tok_at(ts, p)) and is_op_at(ts, p + 1, ".") {
      p += 2
    }
    let table_tok = tok_at(ts, p)
    let table_folded = ident_fold(table_tok) ?? ""
    if current.op == RenameTableOp and table_folded == current.old_key {
      current = with_edit(current, table_tok, replacement_for(current, table_tok))
    }
    p += 1
    let al = parse_source_alias(ts, p, end)
    var alias_key = al.alias_key
    var has_alias = al.has_alias
    p = al.pos
    let known = match current.catalog.schema.tables.get(table_folded) { Ok(_) => true, Err(_) => table_folded == current.target_table }
    let target_src = Source(table_key: table_folded, alias_key: alias_key, has_alias: has_alias, known: known, pseudo: false)
    var target_scopes: List[Scope] = base
    target_scopes += [Scope(sources: [target_src], natural: false)]
    if is_op_at(ts, p, "(") {
      let close = matching_close(ts, p)
      if table_folded == current.target_table and (current.op == RenameColumnOp or current.op == DropCheckOp) {
        var q = p + 1
        while q < close {
          let tok = tok_at(ts, q)
          if is_ident_tok(tok) {
            let folded = ident_fold(tok) ?? ""
            if folded == current.old_key {
              if current.op == RenameColumnOp {
                current = with_edit(current, tok, replacement_for(current, tok))
              } else {
                current = record_hit(current, tok.start, tok.text)
              }
            }
          }
          q += 1
        }
      }
      p = close + 1
    }
    let returning_idx = find_keyword_depth0(ts, p, end, "returning")
    let body_end = if returning_idx >= 0 { returning_idx } else { end }
    if is_word_at(ts, p, "values") {
      current = scan_expr(current, base, {}, [], ts, p + 1, body_end)
    } else if is_word_at(ts, p, "select") or is_word_at(ts, p, "with") {
      current = scan_select(current, base, [], ts, p, body_end)
    }
    if returning_idx >= 0 {
      current = scan_expr(current, target_scopes, {}, [], ts, returning_idx + 1, end)
    }
    return current
  }
  if is_word_at(ts, start, "update") {
    var p = start + 1
    if is_word_at(ts, p, "or") {
      p += 2
    }
    if is_ident_tok(tok_at(ts, p)) and is_op_at(ts, p + 1, ".") {
      p += 2
    }
    let table_tok = tok_at(ts, p)
    let table_folded = ident_fold(table_tok) ?? ""
    if current.op == RenameTableOp and table_folded == current.old_key {
      current = with_edit(current, table_tok, replacement_for(current, table_tok))
    }
    p += 1
    let al = parse_source_alias(ts, p, end)
    p = al.pos
    let known = match current.catalog.schema.tables.get(table_folded) { Ok(_) => true, Err(_) => table_folded == current.target_table }
    let target_src = Source(table_key: table_folded, alias_key: al.alias_key, has_alias: al.has_alias, known: known, pseudo: false)
    let set_idx = find_keyword_depth0(ts, p, end, "set")
    if set_idx < 0 {
      return current
    }
    let from_idx = find_keyword_depth0(ts, set_idx + 1, end, "from")
    let where_idx = find_keyword_depth0(ts, set_idx + 1, end, "where")
    let returning_idx = find_keyword_depth0(ts, set_idx + 1, end, "returning")
    var set_end = end
    if where_idx >= 0 and where_idx < set_end { set_end = where_idx }
    if returning_idx >= 0 and returning_idx < set_end { set_end = returning_idx }
    if from_idx >= 0 and from_idx < set_end { set_end = from_idx }
    var frame_sources: List[Source] = [target_src]
    if from_idx >= 0 {
      var from_end = end
      if where_idx >= 0 and where_idx < from_end { from_end = where_idx }
      if returning_idx >= 0 and returning_idx < from_end { from_end = returning_idx }
      let fs = scan_from(current, base, [], ts, from_idx + 1, from_end)
      current = fs.ctx
      for src in fs.sources {
        frame_sources += [src]
      }
    }
    var scopes: List[Scope] = base
    scopes += [Scope(sources: frame_sources, natural: false)]
    var seg_start = set_idx + 1
    var depth = 0
    var q = set_idx + 1
    while q <= set_end {
      let at_end = q == set_end
      var is_comma = false
      if !at_end {
        let tok = tok_at(ts, q)
        match tok.kind {
          token.Op => {
            if tok.text == "(" {
              depth += 1
            } else if tok.text == ")" and depth > 0 {
              depth -= 1
            } else if tok.text == "," and depth == 0 {
              is_comma = true
            }
          },
          else => {},
        }
      }
      if at_end or is_comma {
        let eq_idx = find_op_depth0(ts, seg_start, q, "=")
        if eq_idx >= 0 {
          current = scan_expr(current, scopes, {}, [], ts, seg_start, eq_idx)
          current = scan_expr(current, scopes, {}, [], ts, eq_idx + 1, q)
        } else {
          current = scan_expr(current, scopes, {}, [], ts, seg_start, q)
        }
        seg_start = q + 1
      }
      q += 1
    }
    if where_idx >= 0 {
      var where_end = end
      if returning_idx >= 0 and returning_idx < where_end { where_end = returning_idx }
      current = scan_expr(current, scopes, {}, [], ts, where_idx + 1, where_end)
    }
    if returning_idx >= 0 {
      current = scan_expr(current, scopes, {}, [], ts, returning_idx + 1, end)
    }
    return current
  }
  if is_word_at(ts, start, "delete") {
    let from_idx = find_keyword_depth0(ts, start + 1, end, "from")
    if from_idx < 0 {
      return current
    }
    var p = from_idx + 1
    if is_ident_tok(tok_at(ts, p)) and is_op_at(ts, p + 1, ".") {
      p += 2
    }
    let table_tok = tok_at(ts, p)
    let table_folded = ident_fold(table_tok) ?? ""
    if current.op == RenameTableOp and table_folded == current.old_key {
      current = with_edit(current, table_tok, replacement_for(current, table_tok))
    }
    p += 1
    let al = parse_source_alias(ts, p, end)
    p = al.pos
    let known = match current.catalog.schema.tables.get(table_folded) { Ok(_) => true, Err(_) => table_folded == current.target_table }
    let target_src = Source(table_key: table_folded, alias_key: al.alias_key, has_alias: al.has_alias, known: known, pseudo: false)
    var scopes: List[Scope] = base
    scopes += [Scope(sources: [target_src], natural: false)]
    let where_idx = find_keyword_depth0(ts, p, end, "where")
    let returning_idx = find_keyword_depth0(ts, p, end, "returning")
    if where_idx >= 0 {
      var where_end = end
      if returning_idx >= 0 and returning_idx < where_end { where_end = returning_idx }
      current = scan_expr(current, scopes, {}, [], ts, where_idx + 1, where_end)
    }
    if returning_idx >= 0 {
      current = scan_expr(current, scopes, {}, [], ts, returning_idx + 1, end)
    }
    return current
  }
  let _ = first
  current
}

pure find_op_depth0(ts: TokList, start: Int, end: Int, op_text: Str) -> Int {
  var depth = 0
  var i = start
  while i < end {
    let tok = tok_at(ts, i)
    match tok.kind {
      token.Op => {
        if tok.text == "(" {
          depth += 1
        } else if tok.text == ")" and depth > 0 {
          depth -= 1
        } else if depth == 0 and tok.text == op_text {
          return i
        }
      },
      else => {},
    }
    i += 1
  }
  -1
}

proc scan_create_trigger(state: EditCtx, ts: TokList) -> EditCtx {
  var current = state
  let total = ts.items.len()
  var i = 0
  if is_word_at(ts, i, "create") {
    i += 1
  }
  if is_word_at(ts, i, "temp") or is_word_at(ts, i, "temporary") {
    i += 1
  }
  if is_word_at(ts, i, "trigger") {
    i += 1
  }
  if is_word_at(ts, i, "if") and is_word_at(ts, i + 1, "not") and is_word_at(ts, i + 2, "exists") {
    i += 3
  }
  if is_ident_tok(tok_at(ts, i)) and is_op_at(ts, i + 1, ".") {
    i += 2
  }
  i += 1
  let on_idx = find_keyword_depth0(ts, i, total, "on")
  if on_idx < 0 {
    return current
  }
  var p = on_idx + 1
  if is_name_tok(tok_at(ts, p)) and is_op_at(ts, p + 1, ".") {
    p += 2
  }
  let table_tok = tok_at(ts, p)
  let table_folded = name_tok_fold(table_tok) ?? ""
  if current.op == RenameTableOp and table_folded == current.old_key {
    current = with_edit(current, table_tok, replacement_for(current, table_tok))
  }
  let known = match current.catalog.schema.tables.get(table_folded) { Ok(_) => true, Err(_) => table_folded == current.target_table }
  let new_src = Source(table_key: table_folded, alias_key: "new", has_alias: true, known: known, pseudo: true)
  let old_src = Source(table_key: table_folded, alias_key: "old", has_alias: true, known: known, pseudo: true)
  let base_scope = Scope(sources: [new_src, old_src], natural: false)
  var base: List[Scope] = [base_scope]
  var update_of_idx = -1
  var u = i
  while u < on_idx {
    if is_word_at(ts, u, "update") and is_word_at(ts, u + 1, "of") {
      update_of_idx = u + 2
    }
    u += 1
  }
  if update_of_idx >= 0 and table_folded == current.target_table and (current.op == RenameColumnOp or current.op == DropCheckOp) {
    var q = update_of_idx
    while q < on_idx {
      let tok = tok_at(ts, q)
      if is_ident_tok(tok) {
        let folded = ident_fold(tok) ?? ""
        if folded == current.old_key {
          if current.op == RenameColumnOp {
            current = with_edit(current, tok, replacement_for(current, tok))
          } else {
            current = record_hit(current, tok.start, tok.text)
          }
        }
      }
      q += 1
    }
  }
  let begin_idx = find_keyword_depth0(ts, p + 1, total, "begin")
  let when_idx = find_keyword_depth0(ts, p + 1, if begin_idx >= 0 { begin_idx } else { total }, "when")
  if when_idx >= 0 {
    let when_end = if begin_idx >= 0 { begin_idx } else { total }
    current = scan_expr(current, base, {}, [], ts, when_idx + 1, when_end)
  }
  if begin_idx < 0 {
    return current
  }
  var depth = 1
  var q = begin_idx + 1
  var body_end = total
  while q < total and depth > 0 {
    let tok = tok_at(ts, q)
    match tok.kind {
      token.Word => {
        if token.is_keyword(tok, "begin") or token.is_keyword(tok, "case") {
          depth += 1
        } else if token.is_keyword(tok, "end") {
          depth -= 1
          if depth == 0 {
            body_end = q
          }
        }
      },
      else => {},
    }
    q += 1
  }
  var seg_start = begin_idx + 1
  var parens = 0
  var s = begin_idx + 1
  while s <= body_end {
    let at_end = s == body_end
    var is_semi = false
    if !at_end {
      let tok = tok_at(ts, s)
      match tok.kind {
        token.Op => {
          if tok.text == "(" {
            parens += 1
          } else if tok.text == ")" and parens > 0 {
            parens -= 1
          } else if tok.text == ";" and parens == 0 {
            is_semi = true
          }
        },
        else => {},
      }
    }
    if at_end or is_semi {
      if seg_start < s {
        current = scan_trigger_body(current, base, ts, seg_start, s)
      }
      seg_start = s + 1
    }
    s += 1
  }
  current
}

pure find_column_pos(columns: List[schema.Column], name: Str) -> Int? {
  let key = ascii_lower(name)
  var found: Int? = null
  var i = 0
  while i < columns.len() and found == null {
    if ascii_lower(columns[i].definition.name) == key {
      let hit: Int? = i
      found = hit
    }
    i += 1
  }
  found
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
    Ok(data) => data.decode_lossy(),
    Err(_) => raw,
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
    canonical_declared_type(dequote_single(given))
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

pure nonconstant_default_error() -> failure.DbError {
  failure.DbError.Sql(message: "Cannot add a column with non-constant default")
}

proc eval_add_default(expr: ast.Expr) -> Result[value.Value, failure.DbError] {
  match expr {
    ast.Literal(item) => Ok(item),
    ast.Boolean(flag) => Ok(if flag { value.SqlInt(1) } else { value.SqlInt(0) }),
    ast.Unary(op, inner) => {
      let item = eval_add_default(inner)?
      match op {
        ast.Identity => Ok(item),
        ast.Negate => {
          match item {
            value.SqlInt(number) => {
              if number == -9223372036854775807 - 1 {
                Ok(value.SqlReal(number.float()))
              } else {
                Ok(value.SqlInt(-number))
              }
            },
            value.SqlReal(number) => Ok(value.SqlReal(-number)),
            else => Err(nonconstant_default_error()),
          }
        },
        ast.BitNot => {
          match item {
            value.SqlInt(number) => Ok(value.SqlInt(-number - 1)),
            else => Err(nonconstant_default_error()),
          }
        },
        else => Err(nonconstant_default_error()),
      }
    },
    ast.Cast(inner, type_name) => {
      let item = eval_add_default(inner)?
      match affinity.cast_value(item, bytes.from_text(type_name)) {
        Ok(casted) => Ok(casted),
        Err(_) => Err(nonconstant_default_error()),
      }
    },
    ast.Collate(inner, _) => eval_add_default(inner),
    else => Err(nonconstant_default_error()),
  }
}

pure check_column_names(columns: List[schema.Column], extra: Str) -> List[Str] {
  var names: List[Str] = []
  for col in columns {
    names += [col.definition.name]
  }
  names += [extra]
  names
}

pure name_in_list(names: List[Str], name: Str) -> Bool {
  let key = ascii_lower(name)
  for item in names {
    if ascii_lower(item) == key {
      return true
    }
  }
  false
}

proc validate_check_expr(expr: ast.Expr, names: List[Str]) -> Result[Unit, failure.DbError] {
  match expr {
    ast.Literal(_) => Ok(()),
    ast.Boolean(_) => Ok(()),
    ast.Parameter(_) => Err(failure.DbError.Sql(message: "parameters prohibited in CHECK constraints")),
    ast.Column(reference) => {
      if reference.schema != null or reference.table != null {
        let qualifier = reference.schema ?? (reference.table ?? "")
        return Err(failure.DbError.Sql(message: "no such column: " + qualifier + "." + reference.name))
      }
      if !name_in_list(names, reference.name) {
        return Err(failure.DbError.Sql(message: "no such column: " + reference.name))
      }
      Ok(())
    },
    ast.Unary(_, inner) => validate_check_expr(inner, names),
    ast.Binary(_, left, right) => {
      validate_check_expr(left, names)?
      validate_check_expr(right, names)
    },
    ast.Pattern(test) => {
      validate_check_expr(test.subject, names)?
      validate_check_expr(test.pattern, names)?
      if test.escape != null {
        let inner = test.escape ?? ast.Literal(value.SqlNull)
        validate_check_expr(inner, names)?
      }
      Ok(())
    },
    ast.Between(test) => {
      validate_check_expr(test.subject, names)?
      validate_check_expr(test.low, names)?
      validate_check_expr(test.high, names)
    },
    ast.In(test) => {
      validate_check_expr(test.subject, names)?
      match test.source {
        ast.InList(items) => {
          for item in items {
            validate_check_expr(item, names)?
          }
          Ok(())
        },
        ast.InSelect(_) => Err(failure.DbError.Sql(message: "subqueries prohibited in CHECK constraints")),
        ast.InTable(_) => Err(failure.DbError.Sql(message: "subqueries prohibited in CHECK constraints")),
      }
    },
    ast.Collate(inner, _) => validate_check_expr(inner, names),
    ast.Cast(inner, _) => validate_check_expr(inner, names),
    ast.Case(case_expr) => {
      if case_expr.subject != null {
        let subject = case_expr.subject ?? ast.Literal(value.SqlNull)
        validate_check_expr(subject, names)?
      }
      for arm in case_expr.arms {
        validate_check_expr(arm.condition, names)?
        validate_check_expr(arm.result, names)?
      }
      if case_expr.otherwise != null {
        let other = case_expr.otherwise ?? ast.Literal(value.SqlNull)
        validate_check_expr(other, names)?
      }
      Ok(())
    },
    ast.Function(call) => {
      if call.over != null {
        return Err(failure.DbError.Sql(message: "misuse of window function " + call.name + "()"))
      }
      for arg in call.args {
        validate_check_expr(arg, names)?
      }
      for term in call.order_by {
        validate_check_expr(term.expr, names)?
      }
      if call.filter != null {
        let filter = call.filter ?? ast.Literal(value.SqlNull)
        validate_check_expr(filter, names)?
      }
      Ok(())
    },
    ast.Exists(_) => Err(failure.DbError.Sql(message: "subqueries prohibited in CHECK constraints")),
    ast.Scalar(_) => Err(failure.DbError.Sql(message: "subqueries prohibited in CHECK constraints")),
    ast.RowValue(items) => {
      for item in items {
        validate_check_expr(item, names)?
      }
      Ok(())
    },
    ast.Raise(_, message_expr) => {
      if message_expr != null {
        let inner = message_expr ?? ast.Literal(value.SqlNull)
        validate_check_expr(inner, names)?
      }
      Ok(())
    },
  }
}

proc alter_tokens(parsed_text: Str) -> Result[TokList, failure.DbError] {
  Ok(make_tokens(parsed_text))
}

type AlterNames = {from_raw: Str, to_token: token.Tok}

proc rename_column_names(parsed_text: Str) -> Result[AlterNames, failure.DbError] {
  let ts = make_tokens(parsed_text)
  let total = ts.items.len()
  var i = 0
  while i < total and !is_word_at(ts, i, "rename") {
    i += 1
  }
  i += 1
  if is_word_at(ts, i, "column") {
    i += 1
  }
  if i >= total {
    return Err(failure.DbError.Misuse(message: "ALTER RENAME has no column name"))
  }
  let from_tok = ts.items[i]
  let from_raw = parsed_text.byte_slice(offset: from_tok.start, length: from_tok.end - from_tok.start)
  var q = i + 1
  while q < total and !is_word_at(ts, q, "to") {
    q += 1
  }
  let to_idx = q + 1
  if to_idx >= total {
    return Err(failure.DbError.Misuse(message: "ALTER RENAME has no new column name"))
  }
  Ok(AlterNames(from_raw: from_raw, to_token: ts.items[to_idx]))
}

proc drop_column_raw(parsed_text: Str) -> Result[Str, failure.DbError] {
  let ts = make_tokens(parsed_text)
  let total = ts.items.len()
  var i = 0
  while i < total and !is_word_at(ts, i, "drop") {
    i += 1
  }
  i += 1
  if is_word_at(ts, i, "column") {
    i += 1
  }
  if i >= total {
    return Err(failure.DbError.Misuse(message: "ALTER DROP has no column name"))
  }
  let tok = ts.items[i]
  Ok(parsed_text.byte_slice(offset: tok.start, length: tok.end - tok.start))
}

proc add_column_source_text(parsed_text: Str) -> Result[Str, failure.DbError] {
  let ts = make_tokens(parsed_text)
  let total = ts.items.len()
  var i = 0
  while i < total and !is_word_at(ts, i, "add") {
    i += 1
  }
  i += 1
  if is_word_at(ts, i, "column") {
    i += 1
  }
  if i >= total {
    return Err(failure.DbError.Misuse(message: "ALTER ADD has no column definition"))
  }
  let start = ts.items[i].start
  let end = ts.items[total - 1].end
  Ok(parsed_text.byte_slice(offset: start, length: end - start))
}

type RawTableRow = {rowid: Int, record: Bytes}

proc collect_table_rows_raw(snapshot: cpage.Snapshot, root: Int, cap: Int) -> Result[List[RawTableRow]] {
  var rows: List[RawTableRow] = []
  for item in tree_table.scan(snapshot, root, tree.Forward, null, cap) {
    rows += [RawTableRow(rowid: item.rowid, record: item.record)]
  }
  Ok(rows)
}

proc collect_index_rows_raw(snapshot: cpage.Snapshot, root: Int, parts: List[ordering.KeyPart], cap: Int) -> Result[List[List[value.Value]]] {
  var rows: List[List[value.Value]] = []
  for entry in tree_index.scan(snapshot, root, parts, tree.Forward, cap) {
    rows += [entry.values]
  }
  Ok(rows)
}

proc rewrite_drop_column_sql(table_sql: Str, drop_pos: Int) -> Result[Str, failure.DbError] {
  let ts = make_tokens(table_sql)
  let layout = table_layout(ts)?
  var col_ordinal = 0
  var target_seg = -1
  var seg_idx = 0
  for seg in layout.segments {
    let first = tok_at(ts, seg.first)
    let is_constraint = match first.kind {
      token.Word => is_table_constraint_start(first),
      else => false,
    }
    if !is_constraint {
      if col_ordinal == drop_pos {
        target_seg = seg_idx
      }
      col_ordinal += 1
    }
    seg_idx += 1
  }
  if target_seg < 0 {
    return Err(failure.DbError.Corrupt(page: 1, message: "stored table SQL is missing a column definition"))
  }
  let seg = layout.segments[target_seg]
  var del_start = 0
  var del_end = 0
  if target_seg + 1 < layout.segments.len() {
    let next_seg = layout.segments[target_seg + 1]
    del_start = ts.items[seg.first].start
    del_end = ts.items[next_seg.first].start
  } else {
    if target_seg <= 0 {
      return Err(failure.DbError.Misuse(message: "cannot drop the only column"))
    }
    let prev = layout.segments[target_seg - 1]
    if prev.comma_after < 0 {
      return Err(failure.DbError.Corrupt(page: 1, message: "stored table SQL is missing a column separator"))
    }
    del_start = ts.items[prev.comma_after].start
    del_end = ts.items[layout.close_index].start
  }
  let prefix = table_sql.byte_slice(offset: 0, length: del_start)
  let suffix = table_sql.byte_slice(offset: del_end, length: table_sql.byte_len() - del_end)
  Ok(prefix + suffix)
}

proc add_column_sql(table_sql: Str, col_text: Str) -> Result[Str, failure.DbError] {
  let ts = make_tokens(table_sql)
  let layout = table_layout(ts)?
  var last_col = -1
  var seg_idx = 0
  for seg in layout.segments {
    let first = tok_at(ts, seg.first)
    let is_constraint = match first.kind {
      token.Word => is_table_constraint_start(first),
      else => false,
    }
    if !is_constraint {
      last_col = seg_idx
    }
    seg_idx += 1
  }
  if last_col < 0 {
    return Err(failure.DbError.Corrupt(page: 1, message: "stored table SQL has no columns"))
  }
  let seg = layout.segments[last_col]
  var offset = 0
  var insertion = ""
  if last_col + 1 < layout.segments.len() {
    if seg.comma_after < 0 {
      return Err(failure.DbError.Corrupt(page: 1, message: "stored table SQL is missing a constraint separator"))
    }
    offset = ts.items[seg.comma_after].end
    insertion = " " + col_text + ","
  } else {
    offset = ts.items[layout.close_index].start
    insertion = ", " + col_text
  }
  let prefix = table_sql.byte_slice(offset: 0, length: offset)
  let suffix = table_sql.byte_slice(offset: offset, length: table_sql.byte_len() - offset)
  Ok(prefix + insertion + suffix)
}

pure negate_default_value(item: value.Value) -> Result[value.Value, failure.DbError] {
  match item {
    value.SqlNull => Ok(value.SqlNull),
    value.SqlInt(number) => {
      if number == -9223372036854775807 - 1 {
        Ok(value.SqlReal(number.float()))
      } else {
        Ok(value.SqlInt(-number))
      }
    },
    value.SqlReal(number) => Ok(value.SqlReal(-number)),
    else => Err(failure.DbError.Unsupported(feature: "default expression", message: "unary default operand is not numeric")),
  }
}

proc eval_column_default(expr: ast.Expr) -> Result[value.Value, failure.DbError] {
  match expr {
    ast.Literal(item) => Ok(item),
    ast.Boolean(flag) => Ok(if flag { value.SqlInt(1) } else { value.SqlInt(0) }),
    ast.Unary(op, inner) => {
      match op {
        ast.Negate => {
          let item = eval_column_default(inner)?
          negate_default_value(item)
        },
        ast.Identity => eval_column_default(inner),
        else => Err(failure.DbError.Unsupported(feature: "default expression", message: "non-literal column default is not supported")),
      }
    },
    ast.Cast(inner, type_name) => {
      let item = eval_column_default(inner)?
      affinity.cast_value(item, bytes.from_text(type_name))
    },
    ast.Collate(inner, _) => eval_column_default(inner),
    else => Err(failure.DbError.Unsupported(feature: "default expression", message: "non-literal column default is not supported")),
  }
}

proc column_default_value(col: schema.Column) -> Result[value.Value, failure.DbError] {
  if col.definition.default_value == null {
    return Ok(affinity.apply_for_storage(col.affinity, value.SqlNull))
  }
  let expr = col.definition.default_value ?? ast.Literal(value.SqlNull)
  let raw = eval_column_default(expr)?
  Ok(affinity.apply_for_storage(col.affinity, raw))
}

pure convert_stored_value(kind: value.Affinity, item: value.Value) -> value.Value {
  match kind {
    value.RealAffinity => match item {
      value.SqlInt(number) => value.SqlReal(number.float()),
      else => item,
    },
    else => item,
  }
}

proc primary_index_of(table: schema.Table) -> Result[schema.Index, failure.DbError] {
  for index in table.indexes {
    if index.automatic and index.root_page == table.root_page {
      return Ok(index)
    }
  }
  Err(failure.DbError.Corrupt(page: table.root_page, message: f"WITHOUT ROWID table {table.name} has no primary key index"))
}

proc primary_parts_of(primary: schema.Index) -> List[ordering.KeyPart] {
  var parts: List[ordering.KeyPart] = []
  for key in primary.keys {
    parts += [ordering.KeyPart(collation: key.collation, descending: key.descending)]
  }
  parts
}

proc rewrite_dropped_rows(snapshot: cpage.Snapshot, table: schema.Table, drop_pos: Int, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let cap = max_payload(limits)
  if table.body.without_rowid {
    let primary = primary_index_of(table)?
    let parts = primary_parts_of(primary)
    var pk_positions: List[Int] = []
    for key in primary.keys {
      if key.column == null {
        return Err(failure.DbError.Corrupt(page: table.root_page, message: f"WITHOUT ROWID table {table.name} has an expression primary key"))
      }
      pk_positions += [key.column ?? 0]
    }
    var layout: List[Int] = []
    for pos in pk_positions {
      layout += [pos]
    }
    for i in range(table.columns.len()) {
      var is_pk = false
      for pos in pk_positions {
        if pos == i {
          is_pk = true
        }
      }
      if !is_pk {
        layout += [i]
      }
    }
    var storage_pos = -1
    for j in range(layout.len()) {
      if layout[j] == drop_pos {
        storage_pos = j
      }
    }
    if storage_pos < 0 {
      return Err(failure.DbError.Misuse(message: "dropped column has no storage position"))
    }
    let rows = match collect_index_rows_raw(snapshot, table.root_page, parts, cap) {
      Ok(found) => found,
      Err(error) => { return Err(to_db_error(error)) },
    }
    var current = snapshot
    for values in rows {
      var full: List[value.Value] = []
      for j in range(layout.len()) {
        let col = table.columns[layout[j]]
        if j < values.len() {
          full += [convert_stored_value(col.affinity, values[j])]
        } else {
          full += [column_default_value(col)?]
        }
      }
      var next_values: List[value.Value] = []
      for j in range(full.len()) {
        if j != storage_pos {
          next_values += [full[j]]
        }
      }
      current = index_write.insert(current, table.root_page, parts, next_values, limits)?
    }
    Ok(current)
  } else {
    let rows = match collect_table_rows_raw(snapshot, table.root_page, cap) {
      Ok(found) => found,
      Err(error) => { return Err(to_db_error(error)) },
    }
    var current = snapshot
    for row in rows {
      let vals = match record.decode(row.record) {
        Ok(decoded) => decoded,
        Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: table.root_page, message: message)) },
        Err(error) => { return Err(to_db_error(error)) },
      }
      var full: List[value.Value] = []
      for i in range(table.columns.len()) {
        let col = table.columns[i]
        var is_alias = false
        if table.rowid_alias != null {
          if (table.rowid_alias ?? -1) == i {
            is_alias = true
          }
        }
        if is_alias {
          full += [value.SqlNull]
        } else if i < vals.len() {
          full += [convert_stored_value(col.affinity, vals[i])]
        } else {
          full += [column_default_value(col)?]
        }
      }
      var next_vals: List[value.Value] = []
      for i in range(full.len()) {
        if i != drop_pos {
          next_vals += [full[i]]
        }
      }
      let encoded = record.encode(next_vals)?
      current = table_write.insert(current, table.root_page, row.rowid, encoded, limits)?
    }
    Ok(current)
  }
}

proc validate_add_checks(table: schema.Table, col: ast.ColumnDef) -> Result[Unit, failure.DbError] {
  let names = check_column_names(table.columns, col.name)
  for rule in col.checks {
    match validate_check_expr(rule.expr, names) {
      Ok(_) => {},
      Err(failure.DbError.Sql {message}) => {
        return Err(failure.DbError.Sql(message: "error in table " + table.name + " after add column: " + message))
      },
      Err(error) => { return Err(error) },
    }
  }
  Ok(())
}

type AlterLookup = {writable: cpage.Snapshot, before: catalog.Catalog, entries: List[Entry], table_entry: Entry?, view_entry: Entry?, display: Str}

proc lookup_alter(snapshot: cpage.Snapshot, schema_name: Str?, name: Str, limits: transaction.Limits) -> Result[AlterLookup, failure.DbError] {
  let writable = space.open(snapshot)?
  let before = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  let display = split_name(schema_name, name)
  if !schema_is_main(schema_name) {
    let none: Entry? = null
    return Ok(AlterLookup(writable: writable, before: before, entries: entries, table_entry: none, view_entry: none, display: display))
  }
  let table_entry = find_kind(entries, "table", name)
  let view_entry = find_kind(entries, "view", name)
  Ok(AlterLookup(writable: writable, before: before, entries: entries, table_entry: table_entry, view_entry: view_entry, display: display))
}

type RequiredTable = {before: catalog.Catalog, entries: List[Entry], entry: Entry, table: schema.Table}

proc require_alter_table(stmt: ast.AlterTable, lookup: AlterLookup, view_error: Str, name_view: Bool, limits: transaction.Limits) -> Result[RequiredTable, failure.DbError] {
  let _ = limits
  if lookup.table_entry == null {
    if lookup.view_entry != null {
      let view = lookup.view_entry ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
      return Err(failure.DbError.Sql(message: if name_view { view_error + " " + quote_ident(view.name) } else { view_error }))
    }
    return Err(failure.DbError.Sql(message: "no such table: " + lookup.display))
  }
  let entry = lookup.table_entry ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
  let lower = ascii_lower(entry.name)
  if lower.starts_with("sqlite_") {
    return Err(failure.DbError.Sql(message: "table " + entry.name + " may not be altered"))
  }
  match lookup.before.unsupported.get(lower) {
    Ok(object) => { return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message)) },
    Err(_) => {},
  }
  let table = match lookup.before.schema.tables.get(lower) {
    Ok(found) => found,
    Err(_) => { return Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: table {entry.name} is missing from the catalog")) },
  }
  if table.root_page == 0 {
    return Err(failure.DbError.Unsupported(feature: "virtual table", message: f"virtual table {table.name} is not supported"))
  }
  let _ = stmt
  Ok({before: lookup.before, entries: lookup.entries, entry: entry, table: table})
}

type PreparedRow = {rowid: Int, kind: Str, name: Str, tbl_name: Str, root: Int, sql: Str?}

proc apply_prepared(snapshot: cpage.Snapshot, rows: List[PreparedRow], limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  var current = snapshot
  for row in rows {
    current = write_schema_row(current, row.rowid, row.kind, row.name, row.tbl_name, row.root, row.sql, limits)?
  }
  Ok(current)
}

pure rename_autoindex(old_table: Str, new_table: Str, auto_name: Str) -> Str {
  let prefix = "sqlite_autoindex_" + old_table + "_"
  if ascii_lower(auto_name).starts_with(ascii_lower(prefix)) {
    let suffix = auto_name.byte_slice(offset: prefix.byte_len(), length: auto_name.byte_len() - prefix.byte_len())
    "sqlite_autoindex_" + new_table + "_" + suffix
  } else {
    auto_name
  }
}

proc rename_sequence_row(snapshot: cpage.Snapshot, old_name: Str, new_name: Str, cat: catalog.Catalog, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  match cat.schema.tables.get("sqlite_sequence") {
    Ok(sequence) => {
      let rows = match collect_table_rows_raw(snapshot, sequence.root_page, max_payload(limits)) {
        Ok(found) => found,
        Err(error) => { return Err(to_db_error(error)) },
      }
      var current = snapshot
      for row in rows {
        let vals = match record.decode(row.record) {
          Ok(decoded) => decoded,
          Err(error) => { return Err(to_db_error(error)) },
        }
        if vals.len() > 0 {
          let matches = match vals[0] {
            value.SqlText(data) => match data.utf8() { Ok(text) => text == old_name, Err(_) => false },
            else => false,
          }
          if matches {
            var next_vals: List[value.Value] = [value.SqlText(bytes.from_text(new_name))]
            for i in range(1, vals.len()) {
              next_vals += [vals[i]]
            }
            let encoded = record.encode(next_vals)?
            current = table_write.insert(current, sequence.root_page, row.rowid, encoded, limits)?
          }
        }
      }
      Ok(current)
    },
    Err(_) => Ok(snapshot),
  }
}

proc rename_table_op(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.AlterTable, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  let _ = parsed
  let new_name = match stmt.action {
    ast.RenameTable(value) => value,
    else => "",
  }
  let lookup = lookup_alter(snapshot, stmt.table.schema, stmt.table.name, limits)?
  if lookup.table_entry == null {
    if lookup.view_entry != null {
      let view = lookup.view_entry ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
      return Err(failure.DbError.Sql(message: "view " + view.name + " may not be altered"))
    }
    return Err(failure.DbError.Sql(message: "no such table: " + lookup.display))
  }
  let entry = lookup.table_entry ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
  let old_lower = ascii_lower(entry.name)
  if old_lower.starts_with("sqlite_") {
    return Err(failure.DbError.Sql(message: "table " + entry.name + " may not be altered"))
  }
  match lookup.before.unsupported.get(old_lower) {
    Ok(object) => { return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message)) },
    Err(_) => {},
  }
  match lookup.before.schema.tables.get(old_lower) {
    Ok(table) => if table.root_page == 0 {
      return Err(failure.DbError.Unsupported(feature: "virtual table", message: f"virtual table {table.name} is not supported"))
    },
    Err(_) => {},
  }
  if ascii_lower(new_name).starts_with("sqlite_") {
    return Err(failure.DbError.Sql(message: "object name reserved for internal use: " + new_name))
  }
  let new_lower = ascii_lower(new_name)
  for item in lookup.entries {
    if item.kind == "table" or item.kind == "index" or item.kind == "view" {
      if ascii_lower(item.name) == new_lower {
        return Err(failure.DbError.Sql(message: "there is already another table or index with this name: " + new_name))
      }
    }
  }
  let quoted_new = quote_ident(new_name)
  var prepared: List[PreparedRow] = []
  for item in lookup.entries {
    let item_key = ascii_lower(item.name)
    let item_unsupported = is_untouchable(lookup.before, item_key)
    if item.kind == "table" {
      let is_target = item_key == old_lower
      if !is_target and item_unsupported {
        continue
      }
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(RenameTableOp, old_lower, old_lower, quoted_new, lookup.before)
      let scanned = scan_create_table(ctx, ts, is_target)?
      let new_sql = apply_edits(ts, scanned.edits)
      if is_target {
        prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: new_name, tbl_name: new_name, root: item.root, sql: new_sql)]
      } else if new_sql != sql_text {
        prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: item.name, tbl_name: item.tbl_name, root: item.root, sql: new_sql)]
      }
    } else if item.kind == "index" {
      if ascii_lower(item.tbl_name) == old_lower {
        if item.sql == null {
          let auto_new = rename_autoindex(entry.name, new_name, item.name)
          prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: auto_new, tbl_name: new_name, root: item.root, sql: null)]
        } else {
          let sql_text = item.sql ?? ""
          let ts = make_tokens(sql_text)
          let ctx = new_ctx(RenameTableOp, old_lower, old_lower, quoted_new, lookup.before)
          let scanned = scan_create_index(ctx, ts)
          let new_sql = apply_edits(ts, scanned.edits)
          prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: item.name, tbl_name: new_name, root: item.root, sql: new_sql)]
        }
      }
    } else if item.kind == "view" {
      if item_unsupported {
        continue
      }
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(RenameTableOp, old_lower, old_lower, quoted_new, lookup.before)
      let scanned = scan_create_view(ctx, ts)
      let new_sql = apply_edits(ts, scanned.edits)
      if new_sql != sql_text {
        prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: item.name, tbl_name: item.tbl_name, root: item.root, sql: new_sql)]
      }
    } else if item.kind == "trigger" {
      if item_unsupported {
        continue
      }
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(RenameTableOp, old_lower, old_lower, quoted_new, lookup.before)
      let scanned = scan_create_trigger(ctx, ts)
      let new_sql = apply_edits(ts, scanned.edits)
      let new_tbl = if ascii_lower(item.tbl_name) == old_lower { new_name } else { item.tbl_name }
      if new_sql != sql_text or new_tbl != item.tbl_name {
        prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: item.name, tbl_name: new_tbl, root: item.root, sql: new_sql)]
      }
    }
  }
  let updated = apply_prepared(lookup.writable, prepared, limits)?
  let with_sequence = rename_sequence_row(updated, entry.name, new_name, lookup.before, limits)?
  finish_change(with_sequence, limits)
}

pure key_constraint_has_column(constraint: ast.KeyConstraint, folded_name: Str) -> Bool {
  for part in constraint.columns {
    match part.expr {
      ast.Column(reference) => {
        if ascii_lower(reference.name) == folded_name {
          return true
        }
      },
      else => {},
    }
  }
  false
}

proc add_column_op(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.AlterTable, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  let col = match stmt.action {
    ast.AddColumn(value) => value,
    else => ast.ColumnDef(name: "", declared_type: null, primary_key: false, primary_key_descending: false, primary_key_conflict: ast.ConflictDefault, autoincrement: false, not_null: false, not_null_conflict: ast.ConflictDefault, unique: false, unique_conflict: ast.ConflictDefault, default_value: null, default_text: null, collation: null, checks: [], references: null, generated: null),
  }
  let lookup = lookup_alter(snapshot, stmt.table.schema, stmt.table.name, limits)?
  let target = require_alter_table(stmt, lookup, "Cannot add a column to a view", false, limits)?
  let table = target.table
  if col.generated != null {
    return Err(failure.DbError.Unsupported(feature: "generated column", message: f"generated column {col.name} is not supported"))
  }
  if col.primary_key {
    return Err(failure.DbError.Sql(message: "Cannot add a PRIMARY KEY column"))
  }
  if col.unique {
    return Err(failure.DbError.Sql(message: "Cannot add a UNIQUE column"))
  }
  if find_column_pos(table.columns, col.name) != null {
    return Err(failure.DbError.Sql(message: "duplicate column name: " + col.name))
  }
  if col.collation != null {
    let name = col.collation ?? ""
    let _ = collation_from_name(name)?
  }
  let normalized = normalize_declared_type(col.declared_type)
  if table.body.strict {
    if normalized == null {
      return Err(failure.DbError.Sql(message: "error in table " + table.name + " after add column: missing datatype for " + table.name + "." + col.name))
    }
    let type_text = normalized ?? ""
    match affinity.strict_type(bytes.from_text(type_text)) {
      Ok(_) => {},
      Err(_) => {
        return Err(failure.DbError.Sql(message: "error in table " + table.name + " after add column: unknown datatype for " + table.name + "." + col.name + ": \"" + type_text + "\""))
      },
    }
  }
  var has_default = false
  var default_is_null = false
  if col.default_value != null {
    let expr = col.default_value ?? ast.Literal(value.SqlNull)
    let evaluated = eval_add_default(expr)?
    has_default = true
    default_is_null = match evaluated {
      value.SqlNull => true,
      else => false,
    }
  }
  if col.not_null {
    if !has_default or default_is_null {
      return Err(failure.DbError.Sql(message: "Cannot add a NOT NULL column with default value NULL"))
    }
  }
  if col.references != null {
    if has_default and !default_is_null {
      return Err(failure.DbError.Sql(message: "Cannot add a REFERENCES column with non-NULL default value"))
    }
  }
  validate_add_checks(table, col)?
  let col_text = add_column_source_text(parsed.text)?
  let entry = target.entry
  let table_sql = entry.sql ?? ""
  let new_sql = add_column_sql(table_sql, col_text)?
  let updated = write_schema_row(lookup.writable, entry.rowid, entry.kind, entry.name, entry.tbl_name, entry.root, new_sql, limits)?
  finish_change(updated, limits)
}

proc drop_column_op(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.AlterTable, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  let column_name = match stmt.action {
    ast.DropColumn(value) => value,
    else => "",
  }
  let lookup = lookup_alter(snapshot, stmt.table.schema, stmt.table.name, limits)?
  let target = require_alter_table(stmt, lookup, "cannot drop column from view", true, limits)?
  let table = target.table
  let entry = target.entry
  let position_opt = find_column_pos(table.columns, column_name)
  if position_opt == null {
    let raw = drop_column_raw(parsed.text)?
    return Err(failure.DbError.Sql(message: "no such column: \"" + raw + "\""))
  }
  let drop_pos = position_opt ?? 0
  let col = table.columns[drop_pos]
  let folded_col = ascii_lower(col.definition.name)
  if table.columns.len() <= 1 {
    return Err(failure.DbError.Sql(message: "cannot drop column " + quote_ident(col.definition.name) + ": no other columns exist"))
  }
  var is_primary = col.definition.primary_key
  if !is_primary {
    for constraint in table.body.keys {
      if constraint.primary and key_constraint_has_column(constraint, folded_col) {
        is_primary = true
      }
    }
  }
  if is_primary {
    return Err(failure.DbError.Sql(message: "cannot drop PRIMARY KEY column: " + quote_ident(col.definition.name)))
  }
  if col.definition.unique {
    return Err(failure.DbError.Sql(message: "cannot drop UNIQUE column: " + quote_ident(col.definition.name)))
  }
  let table_sql = entry.sql ?? ""
  let new_sql = rewrite_drop_column_sql(table_sql, drop_pos)?
  let table_key = ascii_lower(table.name)
  let ts_new = make_tokens(new_sql)
  let ctx_table = new_ctx(DropCheckOp, folded_col, table_key, "", target.before)
  let scanned_table = scan_create_table(ctx_table, ts_new, true)?
  if scanned_table.fk_hit and (!scanned_table.hit or scanned_table.fk_hit_start <= scanned_table.hit_start) {
    return Err(failure.DbError.Sql(message: "error in table " + table.name + " after drop column: unknown column " + quote_ident(scanned_table.fk_display) + " in foreign key definition"))
  }
  if scanned_table.hit {
    return Err(failure.DbError.Sql(message: "error in table " + table.name + " after drop column: no such column: " + scanned_table.hit_display))
  }
  for item in target.entries {
    if item.kind == "index" and ascii_lower(item.tbl_name) == table_key and item.sql != null {
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(DropCheckOp, folded_col, table_key, "", target.before)
      let scanned = scan_create_index(ctx, ts)
      if scanned.hit {
        return Err(failure.DbError.Sql(message: "error in index " + item.name + " after drop column: no such column: " + scanned.hit_display))
      }
    }
  }
  for item in target.entries {
    let skip_unsupported = is_untouchable(target.before, ascii_lower(item.name))
    if item.kind == "view" {
      if skip_unsupported {
        continue
      }
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(DropCheckOp, folded_col, table_key, "", target.before)
      let scanned = scan_create_view(ctx, ts)
      if scanned.using_error != "" {
        return Err(failure.DbError.Sql(message: "error in view " + item.name + " after drop column: " + scanned.using_error))
      }
      if scanned.hit {
        return Err(failure.DbError.Sql(message: "error in view " + item.name + " after drop column: no such column: " + scanned.hit_display))
      }
    } else if item.kind == "trigger" {
      if skip_unsupported {
        continue
      }
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(DropCheckOp, folded_col, table_key, "", target.before)
      let scanned = scan_create_trigger(ctx, ts)
      if scanned.using_error != "" {
        return Err(failure.DbError.Sql(message: "error in trigger " + item.name + " after drop column: " + scanned.using_error))
      }
      if scanned.hit {
        return Err(failure.DbError.Sql(message: "error in trigger " + item.name + " after drop column: no such column: " + scanned.hit_display))
      }
    }
  }
  let rewritten = rewrite_dropped_rows(lookup.writable, table, drop_pos, limits)?
  let updated = write_schema_row(rewritten, entry.rowid, entry.kind, entry.name, entry.tbl_name, entry.root, new_sql, limits)?
  finish_change(updated, limits)
}

proc rename_column_op(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.AlterTable, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  let names = match stmt.action {
    ast.RenameColumn(rename) => rename,
    else => ast.ColumnRename(from: "", to: ""),
  }
  let lookup = lookup_alter(snapshot, stmt.table.schema, stmt.table.name, limits)?
  let target = require_alter_table(stmt, lookup, "cannot rename columns of view", true, limits)?
  let table = target.table
  let entry = target.entry
  let parsed_names = rename_column_names(parsed.text)?
  let from_pos_opt = find_column_pos(table.columns, names.from)
  if from_pos_opt == null {
    return Err(failure.DbError.Sql(message: "no such column: \"" + parsed_names.from_raw + "\""))
  }
  let from_pos = from_pos_opt ?? 0
  let to_folded = ascii_lower(names.to)
  let existing = find_column_pos(table.columns, names.to)
  if existing != null and (existing ?? 0) != from_pos {
    return Err(failure.DbError.Sql(message: "error in table " + table.name + " after rename: duplicate column name: " + names.to))
  }
  if !table.body.without_rowid and (to_folded == "rowid" or to_folded == "_rowid_" or to_folded == "oid") {
    return Err(failure.DbError.Sql(message: "cannot rename to rowid alias: " + names.to))
  }
  let target_token = parsed_names.to_token
  var new_text = names.to
  match target_token.kind {
    token.Quoted(_, decoded) => { new_text = quote_ident(decoded) },
    token.Word => { new_text = target_token.text },
    else => { new_text = names.to },
  }
  let old_key = ascii_lower(names.from)
  let table_key = ascii_lower(table.name)
  var prepared: List[PreparedRow] = []
  for item in lookup.entries {
    let item_key = ascii_lower(item.name)
    let item_unsupported = is_untouchable(target.before, item_key)
    if item.kind == "table" {
      if item_key != table_key and item_unsupported {
        continue
      }
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(RenameColumnOp, old_key, table_key, new_text, target.before)
      let scanned = scan_create_table(ctx, ts, item_key == table_key)?
      let new_sql = apply_edits(ts, scanned.edits)
      if new_sql != sql_text {
        prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: item.name, tbl_name: item.tbl_name, root: item.root, sql: new_sql)]
      }
    } else if item.kind == "index" and item.sql != null {
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(RenameColumnOp, old_key, table_key, new_text, target.before)
      let scanned = scan_create_index(ctx, ts)
      let new_sql = apply_edits(ts, scanned.edits)
      if new_sql != sql_text {
        prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: item.name, tbl_name: item.tbl_name, root: item.root, sql: new_sql)]
      }
    } else if item.kind == "view" {
      if item_unsupported {
        continue
      }
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(RenameColumnOp, old_key, table_key, new_text, target.before)
      let scanned = scan_create_view(ctx, ts)
      if scanned.using_error != "" {
        return Err(failure.DbError.Sql(message: "error in view " + item.name + " after rename: " + scanned.using_error))
      }
      let new_sql = apply_edits(ts, scanned.edits)
      if new_sql != sql_text {
        prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: item.name, tbl_name: item.tbl_name, root: item.root, sql: new_sql)]
      }
    } else if item.kind == "trigger" {
      if item_unsupported {
        continue
      }
      let sql_text = item.sql ?? ""
      let ts = make_tokens(sql_text)
      let ctx = new_ctx(RenameColumnOp, old_key, table_key, new_text, target.before)
      let scanned = scan_create_trigger(ctx, ts)
      if scanned.using_error != "" {
        return Err(failure.DbError.Sql(message: "error in trigger " + item.name + " after rename: " + scanned.using_error))
      }
      let new_sql = apply_edits(ts, scanned.edits)
      if new_sql != sql_text {
        prepared += [PreparedRow(rowid: item.rowid, kind: item.kind, name: item.name, tbl_name: item.tbl_name, root: item.root, sql: new_sql)]
      }
    }
  }
  let updated = apply_prepared(lookup.writable, prepared, limits)?
  finish_change(updated, limits)
}

proc alter_table(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.AlterTable, limits: transaction.Limits) -> Result[ChangeResult, failure.DbError] {
  match stmt.action {
    ast.RenameTable(_) => rename_table_op(snapshot, parsed, stmt, limits),
    ast.RenameColumn(_) => rename_column_op(snapshot, parsed, stmt, limits),
    ast.AddColumn(_) => add_column_op(snapshot, parsed, stmt, limits),
    ast.DropColumn(_) => drop_column_op(snapshot, parsed, stmt, limits),
  }
}
