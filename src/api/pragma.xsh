##! PRAGMA handling over one connection. Reads and sets the required pragmas with SQLite's result columns and conversion rules, refuses every pragma SQLite knows but the engine does not implement with Unsupported before any change, and ignores names SQLite does not know.

use src.catalog.catalog
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.storage.codec.header
use src.storage.integrity
use src.storage.space
use src.storage.tree.source

const READONLY_MESSAGE = "attempt to write a readonly database"

const KNOWN_PRAGMAS: List[Str] = [
  "analysis_limit", "application_id", "auto_vacuum", "automatic_index", "busy_timeout", "cache_size",
  "cache_spill", "case_sensitive_like", "cell_size_check", "checkpoint_fullfsync", "collation_list",
  "compile_options", "count_changes", "data_version", "database_list", "default_cache_size",
  "defer_foreign_keys", "empty_result_callbacks", "encoding", "foreign_key_check", "foreign_key_list",
  "foreign_keys", "freelist_count", "full_column_names", "fullfsync", "function_list", "hard_heap_limit",
  "ignore_check_constraints", "incremental_vacuum", "index_info", "index_list", "index_xinfo",
  "integrity_check", "journal_mode", "journal_size_limit", "legacy_alter_table", "lock_proxy_file",
  "locking_mode", "max_page_count", "mmap_size", "module_list", "optimize", "page_count", "page_size",
  "pragma_list", "query_only", "quick_check", "read_uncommitted", "recursive_triggers",
  "reverse_unordered_selects", "schema_version", "secure_delete", "short_column_names", "shrink_memory",
  "soft_heap_limit", "synchronous", "table_info", "table_list", "table_xinfo", "temp_store",
  "temp_store_directory", "threads", "trusted_schema", "user_version", "wal_autocheckpoint",
  "wal_checkpoint", "writable_schema",
]

const INFO_COLUMNS: List[Str] = ["cid", "name", "type", "notnull", "dflt_value", "pk"]

const XINFO_COLUMNS: List[Str] = ["cid", "name", "type", "notnull", "dflt_value", "pk", "hidden"]

## Connection-local pragma settings and pending deferred foreign key counter state that are not part of the database image. null optional values take the state derived from the connection or header.
export type Settings = {
  auto_vacuum: Int?,
  locked: Bool,
  busy_timeout: Int,
  cache_size: Int,
  ignore_check_constraints: Bool,
  legacy_alter_table: Bool,
  locking_mode: Bool,
  defer_foreign_keys: Bool,
  recursive_triggers: Bool,
  max_page_count: Int,
  trusted_schema: Bool,
  query_only: Bool,
  wal_autocheckpoint: Int,
  journal_size_limit: Int,
  mmap_size: Int,
  temp_store: Int,
  sync_level: Int?,
  durability: conn.DurabilityProfile,
  deferred_pending: Int,
  deferred_savepoints: List[Int],
}

## One connection and its pragma settings.
export type State = {connection: conn.Connection, settings: Settings}

## The state and cursor produced by one PRAGMA statement.
export type Run = {state: State, cursor: conn.Cursor}

## The columns and typed rows of a pragma table-valued function.
export type TableData = {columns: List[Str], rows: List[List[value.Value]]}

## The result of resolving a table-valued function name.
export enum TableFunctionOutcome { PragmaTable(TableData), UnknownFunction }

type ViewColumn = {name: Str, kind: Str}
type ViewSpec = {columns: List[ViewColumn]}
type ForeignKeyRow = {table: Str, rowid: value.Value, parent: Str, fkid: Int}
type IntegrityRequest = {target: Str?, max_errors: Int}

stream materialized_rows(rows: List[List[value.Value]]) -> Stream[List[value.Value]] {
  for row in rows {
    yield row
  }
}

pure ascii_lower(text: Str) -> Str {
  let length = text.byte_len()
  var out: List[Int] = []
  for index in range(length) {
    let byte = text.byte_at(index) ?? 0
    if byte >= 65 and byte <= 90 {
      out += [byte + 32]
    } else {
      out += [byte]
    }
  }
  match bytes.from_ints(out) {
    Ok(data) => data.decode_lossy(),
    Err(_) => text,
  }
}

pure starts_with(text: Str, prefix: Str) -> Bool {
  if text.byte_len() < prefix.byte_len() { return false }
  var index = 0
  while index < prefix.byte_len() {
    if text.byte_at(index) != prefix.byte_at(index) { return false }
    index += 1
  }
  true
}

pure is_digit(byte: Int) -> Bool {
  byte >= 48 and byte <= 57
}

pure is_hex_digit(byte: Int) -> Bool {
  is_digit(byte) or (byte >= 97 and byte <= 102) or (byte >= 65 and byte <= 70)
}

pure hex_value(byte: Int) -> Int {
  if byte >= 48 and byte <= 57 { byte - 48 } else if byte >= 97 and byte <= 102 { byte - 87 } else { byte - 55 }
}

pure get_int32(text: Str) -> Int? {
  let length = text.byte_len()
  if length == 0 { return null }
  var index = 0
  var negative = false
  let first = text.byte_at(0) ?? 0
  if first == 45 {
    negative = true
    index = 1
  } else if first == 43 {
    index = 1
  } else if first == 48 and length >= 3 and ((text.byte_at(1) ?? 0) == 120 or (text.byte_at(1) ?? 0) == 88) and is_hex_digit(text.byte_at(2) ?? 0) {
    var position = 2
    while position < length and (text.byte_at(position) ?? 0) == 48 {
      position += 1
    }
    var count = 0
    var value = 0
    while position < length and count < 8 and is_hex_digit(text.byte_at(position) ?? 0) {
      value = value * 16 + hex_value(text.byte_at(position) ?? 0)
      position += 1
      count += 1
    }
    if position < length and is_hex_digit(text.byte_at(position) ?? 0) { return null }
    if (value.word_and(2147483648)) != 0 { return null }
    let out: Int? = value
    return out
  }
  if index >= length or !is_digit(text.byte_at(index) ?? 0) { return null }
  while index < length and (text.byte_at(index) ?? 0) == 48 {
    index += 1
  }
  var count = 0
  var value = 0
  while index + count < length and count < 11 and is_digit(text.byte_at(index + count) ?? 0) {
    value = value * 10 + ((text.byte_at(index + count) ?? 0) - 48)
    count += 1
  }
  if count > 10 { return null }
  if value > 2147483647 and !(negative and value == 2147483648) { return null }
  if negative { value = -value }
  let out: Int? = value
  out
}

pure sqlite_atoi(text: Str) -> Int {
  let value = get_int32(text)
  if value != null { value ?? 0 } else { 0 }
}

pure parse_i64(text_in: Str) -> Int? {
  let text = text_in
  let length = text.byte_len()
  if length == 0 { return null }
  if length >= 3 and (text.byte_at(0) ?? 0) == 48 and ((text.byte_at(1) ?? 0) == 120 or (text.byte_at(1) ?? 0) == 88) {
    var position = 2
    while position < length and (text.byte_at(position) ?? 0) == 48 {
      position += 1
    }
    var count = 0
    var value = 0
    while position < length and is_hex_digit(text.byte_at(position) ?? 0) {
      if count >= 16 { return null }
      value = value * 16 + hex_value(text.byte_at(position) ?? 0)
      position += 1
      count += 1
    }
    if position != length { return null }
    let out: Int? = value
    return out
  }
  var index = 0
  var negative = false
  let first = text.byte_at(0) ?? 0
  if first == 45 {
    negative = true
    index = 1
  } else if first == 43 {
    index = 1
  }
  if index >= length { return null }
  let start = index
  var value = 0
  while index < length and is_digit(text.byte_at(index) ?? 0) {
    let digit = (text.byte_at(index) ?? 0) - 48
    if value > 922337203685477580 { return null }
    value = value * 10 + digit
    if value < 0 { return null }
    index += 1
  }
  if index == start or index != length { return null }
  if negative {
    if value > 9223372036854775807 { return null }
    let out: Int? = -value
    return out
  }
  let out: Int? = value
  out
}

pure safety_level(text: Str, omit_full: Bool, fallback: Int) -> Int {
  let length = text.byte_len()
  if length == 0 { return fallback }
  let first = text.byte_at(0) ?? 0
  if is_digit(first) {
    if sqlite_atoi(text) != 0 { return 1 }
    return 0
  }
  let lower = ascii_lower(text)
  if lower == "on" or lower == "yes" or lower == "true" { return 1 }
  if lower == "no" or lower == "off" or lower == "false" { return 0 }
  if !omit_full {
    if lower == "extra" { return 3 }
    if lower == "full" { return 2 }
  }
  fallback
}

pure parse_bool(text: Str) -> Bool {
  safety_level(text, true, 0) != 0
}

pure parse_sync_level(text: Str) -> Int {
  let first = text.byte_at(0) ?? 0
  var base = 0
  if is_digit(first) {
    base = sqlite_atoi(text)
  } else {
    base = safety_level(text, false, 1)
  }
  let masked = (base + 1).word_and(7)
  let level = if masked == 0 { 1 } else { masked }
  level - 1
}

pure parse_auto_vacuum(text: Str) -> Int {
  let lower = ascii_lower(text)
  if lower == "none" {
    0
  } else if lower == "full" {
    1
  } else if lower == "incremental" {
    2
  } else {
    let value = sqlite_atoi(text)
    if value >= 0 and value <= 2 { value } else { 0 }
  }
}

pure parse_temp_store(text: Str) -> Int {
  if text.byte_len() == 0 { return 0 }
  let first = text.byte_at(0) ?? 0
  if first >= 48 and first <= 50 { return first - 48 }
  let lower = ascii_lower(text)
  if lower == "file" { 1 } else if lower == "memory" { 2 } else { 0 }
}

pure sync_to_int(level: transaction.SyncLevel) -> Int {
  match level {
    transaction.SyncOff => 0,
    transaction.SyncNormal => 1,
    transaction.SyncFull => 2,
    transaction.SyncExtra => 3,
  }
}

pure int_to_sync(value: Int) -> transaction.SyncLevel {
  if value <= 0 {
    transaction.SyncOff
  } else if value == 1 {
    transaction.SyncNormal
  } else if value == 2 {
    transaction.SyncFull
  } else {
    transaction.SyncExtra
  }
}

pure sync_value(connection: conn.Connection, settings: Settings) -> Int {
  if settings.sync_level != null { settings.sync_level ?? 0 } else { sync_to_int(connection.sync) }
}

pure journal_text(mode: transaction.JournalMode, memory: Bool) -> Str {
  if memory {
    if mode == transaction.NoJournal {
      "off"
    } else {
      "memory"
    }
  } else {
    match mode {
      transaction.DeleteJournal => "delete",
      transaction.TruncateJournal => "truncate",
      transaction.PersistJournal => "persist",
      transaction.MemoryJournal => "memory",
      transaction.WalJournal => "wal",
      transaction.NoJournal => "off",
    }
  }
}

pure journal_request_index(text: Str) -> Int {
  let lower = ascii_lower(text)
  let length = lower.byte_len()
  let modes = ["delete", "persist", "off", "truncate", "memory", "wal"]
  for index in range(modes.len()) {
    let mode = modes[index]
    if length <= mode.byte_len() and mode.byte_slice(offset: 0, length: length) == lower {
      return index
    }
  }
  -1
}

pure journal_from_index(index: Int) -> transaction.JournalMode {
  if index == 0 {
    transaction.DeleteJournal
  } else if index == 1 {
    transaction.PersistJournal
  } else if index == 2 {
    transaction.NoJournal
  } else if index == 3 {
    transaction.TruncateJournal
  } else if index == 4 {
    transaction.MemoryJournal
  } else {
    transaction.WalJournal
  }
}

pure is_memory_connection(connection: conn.Connection) -> Bool {
  connection.snapshot.path == null
}

proc empty_cursor() -> conn.Cursor {
  let rows: List[List[value.Value]] = []
  conn.Cursor(columns: [], rows: materialized_rows(rows))
}

proc done(connection: conn.Connection, settings: Settings, columns: List[Str], rows: List[List[value.Value]]) -> Run {
  Run(state: State(connection: connection, settings: settings), cursor: conn.Cursor(columns: columns, rows: materialized_rows(rows)))
}

proc same_state(state: State) -> Run {
  Run(state: state, cursor: empty_cursor())
}

pure unsupported(name: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: "PRAGMA " + name, message: "unsupported: PRAGMA " + name)
}

pure unsupported_mode(name: Str, mode: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: "PRAGMA " + name, message: "unsupported: PRAGMA " + name + " " + mode)
}

pure readonly_error() -> failure.DbError {
  failure.DbError.ReadOnly(message: READONLY_MESSAGE)
}

pure writable(connection: conn.Connection, settings: Settings) -> Result[Unit, failure.DbError] {
  if connection.mode == conn.OpenReadOnly {
    return Err(readonly_error())
  }
  if settings.query_only {
    return Err(readonly_error())
  }
  Ok(())
}

pure upgrade(connection: conn.Connection) -> conn.Connection {
  var next = connection
  if next.state == transaction.ReadTransaction {
    next.state = transaction.WriteTransaction
  }
  next
}

proc write_header(connection: conn.Connection, settings: Settings, next_header: header.DbHeader) -> Result[conn.Connection, failure.DbError] {
  let _ = writable(connection, settings)?
  let page1 = source.read_page(connection.snapshot, 1)?
  let prefix = header.encode(next_header)?
  let merged = bytes.concat([prefix, page1[100..]])
  let next_snapshot = space.put_page(connection.snapshot, 1, merged, connection.limits)?
  var next = connection
  next.snapshot = next_snapshot
  Ok(upgrade(next))
}

pure signed_from_u32(value: Int) -> Int {
  if value > 2147483647 { value - 4294967296 } else { value }
}

pure u32_from_signed(value: Int) -> Int {
  if value < 0 { value + 4294967296 } else { value }
}

proc arg_text(argument: ast.Expr) -> Result[Str, failure.DbError] {
  match argument {
    ast.Literal(value.SqlText(data)) => Ok(data.decode_lossy()),
    ast.Literal(value.SqlInt(number)) => Ok(f"{number}"),
    ast.Literal(value.SqlReal(number)) => {
      let formatted = number.format_number(conversion: "g", precision: 17)
      match formatted {
        Ok(text) => Ok(text),
        Err(_) => Ok(f"{number}"),
      }
    },
    ast.Literal(value.SqlNull) => Ok(""),
    ast.Literal(value.SqlBlob(data)) => Ok(data.decode_lossy()),
    ast.Column(reference) => Ok(reference.name),
    ast.Unary(ast.Identity, inner) => arg_text(inner),
    ast.Unary(ast.Negate, inner) => {
      let text = arg_text(inner)?
      Ok("-" + text)
    },
    ast.Boolean(flag) => Ok(if flag { "1" } else { "0" }),
    else => Err(failure.DbError.Misuse(message: "unsupported PRAGMA argument")),
  }
}

pure value_text(item: value.Value) -> Str {
  match item {
    value.SqlNull => "",
    value.SqlInt(number) => f"{number}",
    value.SqlReal(number) => {
      let formatted = number.format_number(conversion: "g", precision: 17)
      match formatted {
        Ok(text) => text,
        Err(_) => f"{number}",
      }
    },
    value.SqlText(data) => data.decode_lossy(),
    value.SqlBlob(data) => data.decode_lossy(),
  }
}

pure is_schema_empty(connection: conn.Connection) -> Bool {
  connection.schema.tables.len() == 0 and connection.schema.views.len() == 0 and connection.schema.triggers.len() == 0
}

proc auto_vacuum_locked(connection: conn.Connection, settings: Settings) -> Result[Bool, failure.DbError] {
  if settings.locked { return Ok(true) }
  if !is_schema_empty(connection) { return Ok(true) }
  if connection.snapshot.page_count != 1 { return Ok(true) }
  let current = space.read_header(connection.snapshot)?
  if current.largest_root_page != 0 or current.incremental_vacuum != 0 { return Ok(true) }
  Ok(current.change_counter != 1)
}

proc effective_auto_vacuum(connection: conn.Connection, settings: Settings) -> Result[Int, failure.DbError] {
  if settings.auto_vacuum != null {
    return Ok(settings.auto_vacuum ?? 0)
  }
  let current = space.read_header(connection.snapshot)?
  if current.largest_root_page == 0 {
    Ok(0)
  } else if current.incremental_vacuum != 0 {
    Ok(2)
  } else {
    Ok(1)
  }
}

pure sync_set(connection: conn.Connection, settings: Settings, value: Int) -> State {
  var next_connection = connection
  var next_settings = settings
  if value >= 0 and value <= 3 {
    next_connection.sync = int_to_sync(value)
    next_settings.sync_level = null
  } else {
    next_settings.sync_level = value
  }
  State(connection: next_connection, settings: next_settings)
}

proc header_read(connection: conn.Connection) -> Result[header.DbHeader, failure.DbError] {
  space.read_header(connection.snapshot)
}

proc page_count_value(connection: conn.Connection) -> Result[Int, failure.DbError] {
  if connection.snapshot.path == null and connection.snapshot.page_count == 1 and is_schema_empty(connection) {
    let current = space.read_header(connection.snapshot)?
    if current.change_counter == 1 and current.largest_root_page == 0 and current.incremental_vacuum == 0 {
      return Ok(0)
    }
  }
  Ok(connection.snapshot.page_count)
}

proc table_columns_data(snapshot: cpage.Snapshot, limits: transaction.Limits, name: Str, xinfo: Bool) -> Result[TableData, failure.DbError] {
  let columns = if xinfo { XINFO_COLUMNS } else { INFO_COLUMNS }
  let cat = catalog.load_catalog(snapshot, limits)?
  let lower = ascii_lower(name)
  let found = catalog.find_table(cat, name)?
  if found != null {
    let table = found ?? ast_dummy_table()
    let pk_order = primary_key_ordinals(table)
    var rows: List[List[value.Value]] = []
    var visible_cid = 0
    var index = 0
    while index < table.columns.len() {
      let column = table.columns[index]
      let definition = column.definition
      var hidden = 0
      if column.hidden { hidden = 1 }
      if xinfo or hidden == 0 {
        var declared = ""
        if definition.declared_type != null { declared = definition.declared_type ?? "" }
        let is_rowid_alias = table.rowid_alias != null and (table.rowid_alias ?? -1) == index
        let implicit_not_null = pk_order[index] > 0 and (table.body.without_rowid or table.body.strict) and !is_rowid_alias
        let not_null = if definition.not_null or implicit_not_null { 1 } else { 0 }
        var default_value = value.SqlNull
        if definition.default_text != null {
          default_value = value.SqlText(bytes.from_text(definition.default_text ?? ""))
        }
        let cid = if xinfo { index } else { visible_cid }
        var row: List[value.Value] = [
          value.SqlInt(cid),
          value.SqlText(bytes.from_text(definition.name)),
          value.SqlText(bytes.from_text(declared)),
          value.SqlInt(not_null),
          default_value,
          value.SqlInt(pk_order[index]),
        ]
        if xinfo {
          row += [value.SqlInt(hidden)]
        }
        rows += [row]
        if hidden == 0 {
          visible_cid += 1
        }
      }
      index += 1
    }
    return Ok(TableData(columns: columns, rows: rows))
  }
  if lower == "sqlite_schema" or lower == "sqlite_master" {
    let schema_columns = ["type", "name", "tbl_name", "rootpage", "sql"]
    let schema_types = ["TEXT", "TEXT", "TEXT", "INT", "TEXT"]
    var rows: List[List[value.Value]] = []
    for index in range(schema_columns.len()) {
      var row: List[value.Value] = [
        value.SqlInt(index),
        value.SqlText(bytes.from_text(schema_columns[index])),
        value.SqlText(bytes.from_text(schema_types[index])),
        value.SqlInt(0),
        value.SqlNull,
        value.SqlInt(0),
      ]
      if xinfo {
        row += [value.SqlInt(0)]
      }
      rows += [row]
    }
    return Ok(TableData(columns: columns, rows: rows))
  }
  match cat.unsupported.get(lower) {
    Ok(object) => { return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message)) },
    Err(_) => {}
  }
  match cat.schema.views.get(lower) {
    Ok(view) => {
      let specs = view_column_specs(cat, view)?
      var rows: List[List[value.Value]] = []
      for index in range(specs.columns.len()) {
        let column = specs.columns[index]
        var row: List[value.Value] = [
          value.SqlInt(index),
          value.SqlText(bytes.from_text(column.name)),
          value.SqlText(bytes.from_text(column.kind)),
          value.SqlInt(0),
          value.SqlNull,
          value.SqlInt(0),
        ]
        if xinfo {
          row += [value.SqlInt(0)]
        }
        rows += [row]
      }
      Ok(TableData(columns: columns, rows: rows))
    },
    Err(_) => Ok(TableData(columns: columns, rows: [])),
  }
}

pure lookup_column_index(table: schema.Table, name: Str) -> Int? {
  let lower = ascii_lower(name)
  var found: Int? = null
  for index in range(table.columns.len()) {
    if ascii_lower(table.columns[index].definition.name) == lower {
      found = index
    }
  }
  found
}

pure primary_key_ordinals(table: schema.Table) -> List[Int] {
  var result: List[Int] = []
  for _ in table.columns {
    result += [0]
  }
  var assigned = false
  for constraint in table.body.keys {
    if constraint.primary {
      var ordinal = 1
      for key in constraint.columns {
        match key.expr {
          ast.Column(reference) => {
            let found = lookup_column_index(table, reference.name)
            if found != null {
              let position = found ?? 0
              result[position] = ordinal
              ordinal += 1
            }
          },
          else => {}
        }
      }
      assigned = true
    }
  }
  if !assigned {
    var ordinal = 1
    for index in range(table.columns.len()) {
      if table.columns[index].definition.primary_key {
        result[index] = ordinal
        ordinal += 1
      }
    }
  }
  result
}

pure source_table_for(schema_map: schema.Schema, name_in: Str) -> schema.Table? {
  let key = ascii_lower(name_in)
  match schema_map.tables.get(key) {
    Ok(table) => {
      let found: schema.Table? = table
      found
    },
    Err(_) => {
      let missing: schema.Table? = null
      missing
    },
  }
}

pure source_table_for_source(schema_map: schema.Schema, source: ast.Source?, reference: ast.ColumnRef) -> schema.Table? {
  if source == null { return null }
  match source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex)) {
    ast.FromTable(ts) => {
      let key = if reference.table != null { ascii_lower(reference.table ?? "") } else { "" }
      let table_key = ascii_lower(ts.table.name)
      let alias_key = if ts.alias != null { ascii_lower(ts.alias ?? "") } else { "" }
      if reference.table == null {
        source_table_for(schema_map, ts.table.name)
      } else if key == table_key or (ts.alias != null and key == alias_key) {
        source_table_for(schema_map, ts.table.name)
      } else {
        let missing: schema.Table? = null
        missing
      }
    },
    ast.FromJoin(join) => {
      let left = source_table_for_source(schema_map, join.left, reference)
      if left != null { return left }
      source_table_for_source(schema_map, join.right, reference)
    },
    else => {
      let missing: schema.Table? = null
      missing
    },
  }
}

pure column_label(reference: ast.ColumnRef) -> Str {
  if reference.schema != null {
    (reference.schema ?? "") + "." + (reference.table ?? "") + "." + reference.name
  } else if reference.table != null {
    (reference.table ?? "") + "." + reference.name
  } else {
    reference.name
  }
}

proc validate_view_columns(expr: ast.Expr, schema_map: schema.Schema, source: ast.Source?) -> Result[Unit, failure.DbError] {
  match expr {
    ast.Column(reference) => {
      let table = source_table_for_source(schema_map, source, reference)
      if table == null {
        return Err(failure.DbError.Sql(message: "no such column: " + column_label(reference)))
      }
      let resolved = table ?? ast_dummy_table()
      if lookup_column_index(resolved, reference.name) == null {
        return Err(failure.DbError.Sql(message: "no such column: " + column_label(reference)))
      }
      Ok(())
    },
    ast.Unary(_, inner) => validate_view_columns(inner, schema_map, source),
    ast.Binary(_, left, right) => {
      validate_view_columns(left, schema_map, source)?
      validate_view_columns(right, schema_map, source)
    },
    ast.Pattern(test) => {
      validate_view_columns(test.subject, schema_map, source)?
      validate_view_columns(test.pattern, schema_map, source)?
      if test.escape != null {
        validate_view_columns(test.escape ?? ast.Literal(value.SqlNull), schema_map, source)?
      }
      Ok(())
    },
    ast.Between(range) => {
      validate_view_columns(range.subject, schema_map, source)?
      validate_view_columns(range.low, schema_map, source)?
      validate_view_columns(range.high, schema_map, source)
    },
    ast.In(test) => {
      validate_view_columns(test.subject, schema_map, source)?
      match test.source {
        ast.InList(items) => {
          for item in items {
            validate_view_columns(item, schema_map, source)?
          }
        },
        else => {},
      }
      Ok(())
    },
    ast.Collate(inner, _) => validate_view_columns(inner, schema_map, source),
    ast.Cast(inner, _) => validate_view_columns(inner, schema_map, source),
    ast.Case(node) => {
      if node.subject != null {
        validate_view_columns(node.subject ?? ast.Literal(value.SqlNull), schema_map, source)?
      }
      for arm in node.arms {
        validate_view_columns(arm.condition, schema_map, source)?
        validate_view_columns(arm.result, schema_map, source)?
      }
      if node.otherwise != null {
        validate_view_columns(node.otherwise ?? ast.Literal(value.SqlNull), schema_map, source)?
      }
      Ok(())
    },
    ast.Function(call) => {
      for arg in call.args {
        validate_view_columns(arg, schema_map, source)?
      }
      for term in call.order_by {
        validate_view_columns(term.expr, schema_map, source)?
      }
      if call.filter != null {
        validate_view_columns(call.filter ?? ast.Literal(value.SqlNull), schema_map, source)?
      }
      Ok(())
    },
    ast.RowValue(items) => {
      for item in items {
        validate_view_columns(item, schema_map, source)?
      }
      Ok(())
    },
    ast.Raise(_, payload) => if payload != null {
      validate_view_columns(payload ?? ast.Literal(value.SqlNull), schema_map, source)
    } else {
      Ok(())
    },
    else => Ok(()),
  }
}

proc view_expr_kind(expr: ast.Expr, schema_map: schema.Schema, source: ast.Source?) -> Result[Str, failure.DbError] {
  validate_view_columns(expr, schema_map, source)?
  match expr {
    ast.Column(reference) => {
      let table = source_table_for_source(schema_map, source, reference)
      if table == null { return Ok("") }
      let resolved = table ?? ast_dummy_table()
      let found = lookup_column_index(resolved, reference.name)
      if found == null { return Ok("") }
      let column = resolved.columns[found ?? 0]
      if column.definition.declared_type != null { Ok(column.definition.declared_type ?? "") } else { Ok("BLOB") }
    },
    else => Ok(""),
  }
}

pure ast_dummy_table() -> schema.Table {
  schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
}

proc view_column_specs(cat: catalog.Catalog, view: schema.View) -> Result[ViewSpec, failure.DbError] {
  let select = view.definition.select
  var names: List[Str] = []
  var kinds: List[Str] = []
  match select.body {
    ast.Core(core) => {
      for output in core.columns {
        match output {
          ast.AllColumns => {
            if core.source == null {
              continue
            }
            let source_value = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
            match source_value {
              ast.FromTable(ts) => {
                let table = source_table_for(cat.schema, ts.table.name)
                if table == null {
                  return Err(failure.DbError.Sql(message: "no such table: " + ts.table.name))
                }
                let resolved = table ?? ast_dummy_table()
                for column in resolved.columns {
                  names += [column.definition.name]
                  var kind = "BLOB"
                  if column.definition.declared_type != null { kind = column.definition.declared_type ?? "BLOB" }
                  kinds += [kind]
                }
              },
              else => {
                return Err(failure.DbError.Unsupported(feature: "view table_info", message: "table_info on a join view is not supported"))
              },
            }
          },
          ast.TableColumns(table_name) => {
            var matched: schema.Table? = null
            if core.source != null {
              let source_value = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
              match source_value {
                ast.FromTable(ts) => {
                  let key = ascii_lower(table_name)
                  if ascii_lower(ts.table.name) == key or (ts.alias != null and ascii_lower(ts.alias ?? "") == key) {
                    matched = source_table_for(cat.schema, ts.table.name)
                  }
                },
                else => {},
              }
            }
            if matched == null {
              if core.source != null {
                let source_value = core.source ?? ast.FromTable(ast.TableSource(table: ast.TableName(schema: null, name: ""), alias: null, hint: ast.AnyIndex))
                match source_value {
                  ast.FromTable(ts) => {
                    return Err(failure.DbError.Sql(message: "no such table: " + ts.table.name))
                  },
                  else => {},
                }
              }
            }
            if matched != null {
              let resolved = matched ?? ast_dummy_table()
              for column in resolved.columns {
                names += [column.definition.name]
                var kind = "BLOB"
                if column.definition.declared_type != null { kind = column.definition.declared_type ?? "BLOB" }
                kinds += [kind]
              }
            }
          },
          ast.Output(expression) => {
            var column_name = expression.source_text
            match expression.expr {
              ast.Column(reference) => { column_name = reference.name },
              else => {},
            }
            if expression.alias != null {
              column_name = expression.alias ?? column_name
            }
            names += [column_name]
            kinds += [view_expr_kind(expression.expr, cat.schema, core.source)?]
          },
        }
      }
    },
    else => {
      return Err(failure.DbError.Unsupported(feature: "view table_info", message: "table_info on a compound view is not supported"))
    },
  }
  if view.definition.columns.len() > 0 {
    if view.definition.columns.len() != names.len() {
      return Err(failure.DbError.Unsupported(feature: "view table_info", message: "view column list does not match its select"))
    }
    names = view.definition.columns
  }
  if names.len() != kinds.len() {
    return Err(failure.DbError.Unsupported(feature: "view table_info", message: "view column types cannot be determined"))
  }
  var columns: List[ViewColumn] = []
  for index in range(names.len()) {
    columns += [ViewColumn(name: names[index], kind: kinds[index])]
  }
  Ok(ViewSpec(columns: columns))
}

pure last_space(text: Str) -> Int {
  var index = text.byte_len()
  while index > 0 {
    index -= 1
    if (text.byte_at(index) ?? 0) == 32 {
      return index
    }
  }
  -1
}

pure parse_fk_line(line: Str, names: List[Str]) -> ForeignKeyRow? {
  let last = last_space(line)
  if last < 0 { return null }
  let fkid_text = line.byte_slice(offset: last + 1)
  let fkid = match fkid_text.parse_int() {
    Ok(number) => number,
    Err(_) => { return null },
  }
  let rest = line.byte_slice(offset: 0, length: last)
  var best: ForeignKeyRow? = null
  var best_length = 0
  for candidate in names {
    let suffix_length = candidate.byte_len() + 1
    if rest.byte_len() > suffix_length {
      let tail = rest.byte_slice(offset: rest.byte_len() - candidate.byte_len())
      if ascii_lower(tail) == ascii_lower(candidate) and (rest.byte_at(rest.byte_len() - suffix_length) ?? 0) == 32 {
        let head = rest.byte_slice(offset: 0, length: rest.byte_len() - candidate.byte_len() - 1)
        let row_split = last_space(head)
        if row_split >= 0 {
          let table = head.byte_slice(offset: 0, length: row_split)
          let rowid_text = head.byte_slice(offset: row_split + 1)
          var rowid_ok = true
          var rowid = value.SqlNull
          if rowid_text == "NULL" {
            rowid = value.SqlNull
          } else {
            match rowid_text.parse_int() {
              Ok(number) => rowid = value.SqlInt(number),
              Err(_) => { rowid_ok = false },
            }
          }
          var table_known = false
          for name in names {
            if ascii_lower(name) == ascii_lower(table) {
              table_known = true
            }
          }
          if rowid_ok and table_known and candidate.byte_len() >= best_length {
            best_length = candidate.byte_len()
            best = ForeignKeyRow(table: table, rowid: rowid, parent: candidate, fkid: fkid)
          }
        }
      }
    }
  }
  best
}

pure never_used_page(line: Str) -> Int? {
  let suffix = " is never used"
  if line.byte_len() <= 5 + suffix.byte_len() { return null }
  if line.byte_slice(offset: 0, length: 5) != "Page " { return null }
  if line.byte_slice(offset: line.byte_len() - suffix.byte_len(), length: suffix.byte_len()) != suffix { return null }
  let number_text = line.byte_slice(offset: 5, length: line.byte_len() - 5 - suffix.byte_len())
  match number_text.parse_int() {
    Ok(number) => { let out: Int? = number; out },
    Err(_) => null,
  }
}

proc integrity_number(argument: ast.Expr) -> Int? {
  match argument {
    ast.Literal(value.SqlText(_)) => null,
    ast.Literal(value.SqlBlob(_)) => null,
    ast.Literal(value.SqlNull) => null,
    ast.Column(_) => null,
    ast.Boolean(_) => null,
    ast.Unary(_, inner) => integrity_number(inner),
    else => integrity_int_text(argument),
  }
}

proc integrity_int_text(argument: ast.Expr) -> Int? {
  match arg_text(argument) {
    Ok(text) => get_int32(text),
    Err(_) => null,
  }
}

proc integrity_request(argument: ast.Expr?) -> Result[IntegrityRequest, failure.DbError] {
  if argument == null {
    return Ok(IntegrityRequest(target: null, max_errors: 100))
  }
  let actual = argument ?? ast.Literal(value.SqlNull)
  let number = integrity_number(actual)
  if number != null {
    let raw = number ?? 0
    let limit = if raw > 0 { raw } else { 100 }
    return Ok(IntegrityRequest(target: null, max_errors: limit))
  }
  let text = arg_text(actual)?
  Ok(IntegrityRequest(target: text, max_errors: 100))
}

proc integrity_rows(connection: conn.Connection, quick: Bool, table_arg: Str?, max_errors: Int) -> Result[List[List[value.Value]], failure.DbError> {
  if table_arg != null {
    let name = table_arg ?? ""
    let lower = ascii_lower(name)
    if !(lower == "sqlite_schema" or lower == "sqlite_master") {
      match catalog.load_catalog(connection.snapshot, connection.limits) {
        Ok(cat) => {
          let found = catalog.find_table(cat, name)?
          if found == null {
            match cat.schema.views.get(lower) {
              Ok(_) => {
                let ok_row: List[value.Value] = [value.SqlText(bytes.from_text("ok"))]
                return Ok([ok_row])
              },
              Err(_) => return Err(failure.DbError.Sql(message: "no such table: " + name)),
            }
          }
        },
        Err(error) => match error {
          failure.DbError.Corrupt {..} => {},
          else => { return Err(error) },
        },
      }
    }
  }
  let lines = if quick {
    integrity.quick_check(connection.snapshot, connection.limits, table_arg, max_errors)?
  } else {
    integrity.integrity_check(connection.snapshot, connection.limits, table_arg, max_errors)?
  }
  let pointer_maps = space.pointer_map_pages(connection.snapshot)?
  var rows: List[List[value.Value]] = []
  for line in lines {
    var skip = false
    if pointer_maps.len() > 0 {
      let page = never_used_page(line)
      if page != null {
        for number in pointer_maps {
          if (page ?? 0) == number { skip = true }
        }
      }
    }
    if !skip {
      rows += [[value.SqlText(bytes.from_text(line))]]
    }
  }
  if rows.len() == 0 {
    rows += [[value.SqlText(bytes.from_text("ok"))]]
  }
  Ok(rows)
}

proc foreign_key_rows(connection: conn.Connection, table_arg: Str?) -> Result[List[List[value.Value]], failure.DbError> {
  let cat = catalog.load_catalog(connection.snapshot, connection.limits)?
  if table_arg != null {
    let name = table_arg ?? ""
    match catalog.find_table(cat, name) {
      Ok(found) => {
        if found == null {
          match cat.schema.views.get(ascii_lower(name)) {
            Ok(_) => {},
            Err(_) => return Err(failure.DbError.Sql(message: "no such table: " + name)),
          }
        }
      },
      Err(error) => return Err(error),
    }
  }
  let lines = integrity.foreign_key_check(connection.snapshot, connection.limits)?
  var names: List[Str] = []
  for {key: ignored, value: table} in cat.schema.tables {
    names += [table.name]
  }
  var rows: List[List[value.Value]] = []
  for line in lines {
    let parsed = parse_fk_line(line, names)
    if parsed == null {
      return Err(failure.DbError.Corrupt(page: 1, message: "unparsable foreign_key_check line: " + line))
    }
    let row = parsed ?? ForeignKeyRow(table: "", rowid: value.SqlNull, parent: "", fkid: 0)
    var keep = true
    if table_arg != null {
      keep = ascii_lower(row.table) == ascii_lower(table_arg ?? "")
    }
    if keep {
      rows += [[value.SqlText(bytes.from_text(row.table)), row.rowid, value.SqlText(bytes.from_text(row.parent)), value.SqlInt(row.fkid)]]
    }
  }
  Ok(rows)
}

pure encode_bool(flag: Bool) -> Str {
  if flag { "1" } else { "0" }
}

pure optional_int(value: Int?) -> Str {
  if value != null { f"{value ?? 0}" } else { "x" }
}

pure decode_optional(text: Str) -> Int? {
  if text == "x" { return null }
  let parsed = text.parse_int()
  match parsed {
    Ok(number) => {
      let out: Int? = number
      out
    },
    Err(_) => null,
  }
}

pure encode_durability(profile: conn.DurabilityProfile) -> Str {
  if profile == conn.UnsafeNonDurable { "unsafe" } else { "durable" }
}

pure decode_durability(text: Str) -> conn.DurabilityProfile {
  if text == "unsafe" { conn.UnsafeNonDurable } else { conn.Durable }
}

## Returns the connection-local pragma settings SQLite uses for a freshly opened connection, carrying the given durability profile.
export pure defaults(durability: conn.DurabilityProfile = conn.Durable) -> Settings {
  Settings(
    auto_vacuum: null,
    locked: false,
    busy_timeout: 0,
    cache_size: -2000,
    ignore_check_constraints: false,
    legacy_alter_table: false,
    locking_mode: false,
    defer_foreign_keys: false,
    recursive_triggers: false,
    max_page_count: 4294967294,
    trusted_schema: true,
    query_only: false,
    wal_autocheckpoint: 1000,
    journal_size_limit: -1,
    mmap_size: 0,
    temp_store: 0,
    sync_level: null,
    durability: durability,
    deferred_pending: 0,
    deferred_savepoints: [],
  )
}

## Wraps a connection with the default pragma settings.
export pure initial(connection: conn.Connection) -> State {
  State(connection: connection, settings: defaults())
}

## Returns the durability profile carried in a connection's encoded pragma settings.
export pure durability_of(connection: conn.Connection) -> conn.DurabilityProfile {
  decode(connection.pragmas).durability
}

pure encode_int_list(items: List[Int]) -> Str {
  var parts: List[Str] = []
  for item in items {
    parts += [f"{item}"]
  }
  parts.join(",")
}

pure decode_int_list(text: Str) -> List[Int] {
  if text == "" { return [] }
  var out: List[Int] = []
  for part in text.split(separator: ",") {
    out += [part.parse_int() ?? 0]
  }
  out
}

## Encodes settings as one text value so a connection record can carry them without a contract import cycle. Empty text decodes to defaults.
export pure encode(settings: Settings) -> Str {
  let parts = [
    "v1",
    "av=" + optional_int(settings.auto_vacuum),
    "lk=" + encode_bool(settings.locked),
    "bt=" + f"{settings.busy_timeout}",
    "cs=" + f"{settings.cache_size}",
    "ic=" + encode_bool(settings.ignore_check_constraints),
    "la=" + encode_bool(settings.legacy_alter_table),
    "lm=" + encode_bool(settings.locking_mode),
    "df=" + encode_bool(settings.defer_foreign_keys),
    "rt=" + encode_bool(settings.recursive_triggers),
    "mp=" + f"{settings.max_page_count}",
    "ts=" + encode_bool(settings.trusted_schema),
    "qo=" + encode_bool(settings.query_only),
    "wa=" + f"{settings.wal_autocheckpoint}",
    "js=" + f"{settings.journal_size_limit}",
    "mm=" + f"{settings.mmap_size}",
    "tst=" + f"{settings.temp_store}",
    "sy=" + optional_int(settings.sync_level),
    "du=" + encode_durability(settings.durability),
    "dp=" + f"{settings.deferred_pending}",
    "dsp=" + encode_int_list(settings.deferred_savepoints),
  ]
  parts.join(";")
}

## Decodes settings produced by encode; empty text gives defaults.
export pure decode(text: Str) -> Settings {
  var settings = defaults()
  if text == "" { return settings }
  for part in text.split(separator: ";") {
    let halves = part.split(separator: "=")
    if halves.len() != 2 { continue }
    let key = halves[0]
    let value = halves[1]
    if key == "av" {
      settings.auto_vacuum = decode_optional(value)
    } else if key == "lk" {
      settings.locked = value == "1"
    } else if key == "bt" {
      settings.busy_timeout = value.parse_int() ?? settings.busy_timeout
    } else if key == "cs" {
      settings.cache_size = value.parse_int() ?? settings.cache_size
    } else if key == "ic" {
      settings.ignore_check_constraints = value == "1"
    } else if key == "la" {
      settings.legacy_alter_table = value == "1"
    } else if key == "lm" {
      settings.locking_mode = value == "1"
    } else if key == "df" {
      settings.defer_foreign_keys = value == "1"
    } else if key == "rt" {
      settings.recursive_triggers = value == "1"
    } else if key == "mp" {
      settings.max_page_count = value.parse_int() ?? settings.max_page_count
    } else if key == "ts" {
      settings.trusted_schema = value == "1"
    } else if key == "qo" {
      settings.query_only = value == "1"
    } else if key == "wa" {
      settings.wal_autocheckpoint = value.parse_int() ?? settings.wal_autocheckpoint
    } else if key == "js" {
      settings.journal_size_limit = value.parse_int() ?? settings.journal_size_limit
    } else if key == "mm" {
      settings.mmap_size = value.parse_int() ?? settings.mmap_size
    } else if key == "tst" {
      settings.temp_store = value.parse_int() ?? settings.temp_store
    } else if key == "sy" {
      settings.sync_level = decode_optional(value)
    } else if key == "du" {
      settings.durability = decode_durability(value)
    } else if key == "dp" {
      settings.deferred_pending = value.parse_int() ?? settings.deferred_pending
    } else if key == "dsp" {
      settings.deferred_savepoints = decode_int_list(value)
    }
  }
  settings
}

## Returns the connection with the flags and pending deferred foreign key counters SQLite clears when a transaction ends or an autocommit statement reaches the database: defer_foreign_keys and pending violations. recursive_triggers is a persistent connection setting and survives.
export pure reset_defer_foreign_keys(connection: conn.Connection) -> conn.Connection {
  if connection.pragmas == "" { return connection }
  let settings = decode(connection.pragmas)
  if !settings.defer_foreign_keys and settings.deferred_pending == 0 and settings.deferred_savepoints.len() == 0 { return connection }
  var cleared = settings
  cleared.defer_foreign_keys = false
  cleared.deferred_pending = 0
  cleared.deferred_savepoints = []
  var next = connection
  next.pragmas = encode(cleared)
  next
}

## Pending deferred foreign key violations counted for the transaction, as SQLite's constraint counters hold them.
export pure deferred_pending(connection: conn.Connection) -> Int {
  decode(connection.pragmas).deferred_pending
}

## Updates the pending deferred violation count after a statement, ignoring resolutions while none are pending as SQLite's foreign key counter guard does.
export pure note_deferred_violations(connection: conn.Connection, created: Int, resolved: Int) -> conn.Connection {
  if created == 0 and resolved == 0 { return connection }
  var settings = decode(connection.pragmas)
  var pending = settings.deferred_pending
  if pending == 0 {
    pending = created
  } else {
    pending = pending - resolved + created
    if pending < 0 { pending = 0 }
  }
  settings.deferred_pending = pending
  var next = connection
  next.pragmas = encode(settings)
  next
}

## Records the current pending count for a new savepoint frame.
export pure push_deferred_savepoint(connection: conn.Connection) -> conn.Connection {
  var settings = decode(connection.pragmas)
  settings.deferred_savepoints = settings.deferred_savepoints + [settings.deferred_pending]
  var next = connection
  next.pragmas = encode(settings)
  next
}

## Drops savepoint frame counters after frames are released down to keep frames remain.
export pure trim_deferred_savepoints(connection: conn.Connection, keep: Int) -> conn.Connection {
  var settings = decode(connection.pragmas)
  if keep >= settings.deferred_savepoints.len() { return connection }
  var kept: List[Int] = []
  var index = 0
  while index < keep and index < settings.deferred_savepoints.len() {
    kept += [settings.deferred_savepoints[index]]
    index += 1
  }
  settings.deferred_savepoints = kept
  var next = connection
  next.pragmas = encode(settings)
  next
}

## Restores the pending count saved at the savepoint frame index and truncates later frame counters, as ROLLBACK TO does with SQLite's constraint counters.
export pure restore_deferred_savepoint(connection: conn.Connection, index: Int) -> conn.Connection {
  var settings = decode(connection.pragmas)
  if index < 0 or index >= settings.deferred_savepoints.len() { return connection }
  let restored = settings.deferred_savepoints[index]
  var kept: List[Int] = []
  var position = 0
  while position <= index {
    kept += [settings.deferred_savepoints[position]]
    position += 1
  }
  settings.deferred_pending = restored
  settings.deferred_savepoints = kept
  var next = connection
  next.pragmas = encode(settings)
  next
}

## True when running the named pragma under SQLite's rules reads the database, so an autocommit statement running it clears defer_foreign_keys.
export pure pragma_reads_database(name_in: Str) -> Bool {
  let name = ascii_lower(name_in)
  name in ["application_id", "data_version", "freelist_count", "incremental_vacuum", "index_list", "integrity_check", "journal_mode", "max_page_count", "optimize", "page_count", "quick_check", "schema_version", "table_info", "table_xinfo", "table_list", "user_version", "wal_checkpoint"]
}

## Resolves a pragma table-valued function name and its argument values to typed columns and rows; names SQLite does not know return UnknownFunction, known pragma functions the engine lacks return Unsupported.
export proc table_function(snapshot: cpage.Snapshot, limits: transaction.Limits, name: Str, args: List[value.Value]) -> Result[TableFunctionOutcome, failure.DbError] {
  let lower = ascii_lower(name)
  if lower == "pragma_table_info" or lower == "pragma_table_xinfo" {
    let xinfo = lower == "pragma_table_xinfo"
    if args.len() > 2 {
      return Err(failure.DbError.Sql(message: f"too many arguments on {lower}() - max 2"))
    }
    if args.len() == 0 {
      let columns = if xinfo { XINFO_COLUMNS } else { INFO_COLUMNS }
      return Ok(PragmaTable(TableData(columns: columns, rows: [])))
    }
    if args.len() == 2 {
      let schema_text = ascii_lower(value_text(args[1]))
      if schema_text == "temp" {
        return Err(failure.DbError.Unsupported(feature: "temp pragma schema", message: "PRAGMA temp schema is not supported"))
      }
      if schema_text != "main" {
        return Err(failure.DbError.Sql(message: "unknown database " + value_text(args[1])))
      }
    }
    let table_name = value_text(args[0])
    let data = table_columns_data(snapshot, limits, table_name, xinfo)?
    return Ok(PragmaTable(data))
  }
  if starts_with(lower, "pragma_") {
    return Err(failure.DbError.Unsupported(feature: "table-valued function", message: "table-valued function " + name + " is not supported"))
  }
  Ok(UnknownFunction)
}

## Runs one parsed PRAGMA statement and returns the next state and cursor. Unknown names do nothing; known but unimplemented pragmas fail with Unsupported before any change.
export proc execute(state: State, pragma: ast.Pragma) -> Result[Run, failure.DbError] {
  let connection = state.connection
  let settings = state.settings
  if pragma.schema != null {
    let schema_name = ascii_lower(pragma.schema ?? "")
    if schema_name != "main" {
      if schema_name == "temp" {
        return Err(failure.DbError.Unsupported(feature: "temp pragma schema", message: f"PRAGMA temp.{pragma.name} is not supported"))
      }
      return Err(failure.DbError.Sql(message: "unknown database " + (pragma.schema ?? "")))
    }
  }
  let name = ascii_lower(pragma.name)
  if name not in KNOWN_PRAGMAS {
    return Ok(same_state(state))
  }
  match name {
    "application_id" => {
      if pragma.argument == null {
          let current = header_read(connection)?
          let text = signed_from_u32(current.application_id)
          return Ok(done(connection, settings, ["application_id"], [[value.SqlInt(text)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          let parsed = sqlite_atoi(text)
          let current = header_read(connection)?
          var next_header = current
          next_header.application_id = u32_from_signed(parsed)
          let next_connection = write_header(connection, settings, next_header)?
          var next_settings = settings
          next_settings.locked = true
          return Ok(done(next_connection, next_settings, [], []))
      }
    },
    "user_version" => {
      if pragma.argument == null {
          let current = header_read(connection)?
          return Ok(done(connection, settings, ["user_version"], [[value.SqlInt(current.user_version)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          let parsed = sqlite_atoi(text)
          let current = header_read(connection)?
          var next_header = current
          next_header.user_version = parsed
          let next_connection = write_header(connection, settings, next_header)?
          var next_settings = settings
          next_settings.locked = true
          return Ok(done(next_connection, next_settings, [], []))
      }
    },
    "auto_vacuum" => {
      if pragma.argument == null {
          let value = effective_auto_vacuum(connection, settings)?
          return Ok(done(connection, settings, ["auto_vacuum"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          let requested = parse_auto_vacuum(text)
          let current = effective_auto_vacuum(connection, settings)?
          let locked = auto_vacuum_locked(connection, settings)?
          let requested_enabled = requested != 0
          let current_enabled = current != 0
          var next_settings = settings
          if locked and requested_enabled != current_enabled {
            return Ok(done(connection, next_settings, [], []))
          }
          if requested_enabled {
            let _ = writable(connection, settings)?
            let next_snapshot = space.set_auto_vacuum(connection.snapshot, requested, connection.limits)?
            var next_connection = connection
            next_connection.snapshot = next_snapshot
            next_settings.auto_vacuum = requested
            return Ok(done(upgrade(next_connection), next_settings, [], []))
          } else {
            next_settings.auto_vacuum = 0
          }
          return Ok(done(connection, next_settings, [], []))
      }
    },
    "incremental_vacuum" => {
      let _ = writable(connection, settings)?
      let current = header_read(connection)?
      var limit = 2147483647
      if pragma.argument != null {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
        let text = arg_text(argument)?
        let parsed = get_int32(text)
        if parsed != null and (parsed ?? 0) > 0 {
          limit = parsed ?? 2147483647
        }
      }
      if current.largest_root_page != 0 {
        var next_settings = settings
        next_settings.locked = true
        if current.freelist_pages > 0 {
          let vacuumed = space.incremental_vacuum(connection.snapshot, limit, connection.limits)?
          var rows: List[List[value.Value]] = []
          for _ in range(vacuumed.steps) {
            rows += [[]]
          }
          var next_connection = connection
          next_connection.snapshot = vacuumed.snapshot
          return Ok(done(upgrade(next_connection), next_settings, [], rows))
        }
        return Ok(done(connection, next_settings, [], []))
      }
      let next_snapshot = space.set_schema_cookie(connection.snapshot, current.schema_cookie, connection.limits)?
      var next_connection = connection
      next_connection.snapshot = next_snapshot
      var next_settings = settings
      next_settings.locked = true
      return Ok(done(upgrade(next_connection), next_settings, [], []))
    },
    "page_count" => {
      let value = page_count_value(connection)?
      return Ok(done(connection, settings, ["page_count"], [[value.SqlInt(value)]]))
    },
    "page_size" => {
      if pragma.argument == null {
          let value = connection.snapshot.format.page_size
          return Ok(done(connection, settings, ["page_size"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          let requested = sqlite_atoi(text)
          if requested == connection.snapshot.format.page_size {
            return Ok(done(connection, settings, [], []))
          } else {
            Err(failure.DbError.Unsupported(feature: "PRAGMA page_size", message: f"page_size {requested} is not supported"))
          }
      }
    },
    "max_page_count" => {
      if pragma.argument == null {
          return Ok(done(connection, settings, ["max_page_count"], [[value.SqlInt(settings.max_page_count)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          let parsed = parse_i64(text) ?? 0
          var limit = parsed
          if limit < 0 {
            limit = 0
          } else if limit > 4294967294 {
            limit = 4294967294
          }
          var next_settings = settings
          if limit != 0 {
            let current_pages = page_count_value(connection)?
            let floor_value = if current_pages > limit { current_pages } else { limit }
            next_settings.max_page_count = floor_value
          }
          return Ok(done(connection, next_settings, ["max_page_count"], [[value.SqlInt(next_settings.max_page_count)]]))
      }
    },
    "busy_timeout" => {
      if pragma.argument == null {
          return Ok(done(connection, settings, ["timeout"], [[value.SqlInt(settings.busy_timeout)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var next_settings = settings
          let parsed = get_int32(text)
          if parsed != null {
            let value = parsed ?? 0
            if value < 0 {
              next_settings.busy_timeout = 0
            } else {
              next_settings.busy_timeout = value
            }
          }
          return Ok(done(connection, next_settings, ["timeout"], [[value.SqlInt(next_settings.busy_timeout)]]))
      }
    },
    "cache_size" => {
      if pragma.argument == null {
          return Ok(done(connection, settings, ["cache_size"], [[value.SqlInt(settings.cache_size)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var next_settings = settings
          next_settings.cache_size = sqlite_atoi(text)
          return Ok(done(connection, next_settings, [], []))
      }
    },
    "foreign_keys" => {
      if pragma.argument == null {
          let value = if connection.foreign_keys { 1 } else { 0 }
          return Ok(done(connection, settings, ["foreign_keys"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var next_connection = connection
          if connection.state == transaction.AutoCommit {
            next_connection.foreign_keys = parse_bool(text)
          }
          return Ok(done(next_connection, settings, [], []))
      }
    },
    "ignore_check_constraints" => {
      if pragma.argument == null {
          let value = if settings.ignore_check_constraints { 1 } else { 0 }
          return Ok(done(connection, settings, ["ignore_check_constraints"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var next_settings = settings
          next_settings.ignore_check_constraints = parse_bool(text)
          return Ok(done(connection, next_settings, [], []))
      }
    },
    "defer_foreign_keys" => {
      if pragma.argument == null {
          let value = if settings.defer_foreign_keys { 1 } else { 0 }
          return Ok(done(connection, settings, ["defer_foreign_keys"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          let enabled = parse_bool(text)
          var next_settings = settings
          next_settings.defer_foreign_keys = enabled
          if !enabled { next_settings.deferred_pending = 0 }
          return Ok(done(connection, next_settings, [], []))
      }
    },
    "recursive_triggers" => {
      if pragma.argument == null {
          let value = if settings.recursive_triggers { 1 } else { 0 }
          return Ok(done(connection, settings, ["recursive_triggers"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var next_settings = settings
          next_settings.recursive_triggers = parse_bool(text)
          return Ok(done(connection, next_settings, [], []))
      }
    },
    "legacy_alter_table" => {
      if pragma.argument == null {
          let value = if settings.legacy_alter_table { 1 } else { 0 }
          return Ok(done(connection, settings, ["legacy_alter_table"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var next_settings = settings
          next_settings.legacy_alter_table = parse_bool(text)
          return Ok(done(connection, next_settings, [], []))
      }
    },
    "trusted_schema" => {
      if pragma.argument == null {
          let value = if settings.trusted_schema { 1 } else { 0 }
          return Ok(done(connection, settings, ["trusted_schema"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var next_settings = settings
          next_settings.trusted_schema = parse_bool(text)
          return Ok(done(connection, next_settings, [], []))
      }
    },
    "query_only" => {
      if pragma.argument == null {
          let value = if settings.query_only { 1 } else { 0 }
          return Ok(done(connection, settings, ["query_only"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var next_settings = settings
          next_settings.query_only = parse_bool(text)
          return Ok(done(connection, next_settings, [], []))
      }
    },
    "synchronous" => {
      if pragma.argument == null {
          let value = sync_value(connection, settings)
          return Ok(done(connection, settings, ["synchronous"], [[value.SqlInt(value)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          if connection.state != transaction.AutoCommit {
            return Err(failure.DbError.Sql(message: "Safety level may not be changed inside a transaction"))
          }
          let text = arg_text(argument)?
          let value = parse_sync_level(text)
          if value == 0 and !is_memory_connection(connection) and settings.durability != conn.UnsafeNonDurable {
            return Err(failure.DbError.Unsupported(feature: "synchronous OFF", message: "unsupported: PRAGMA synchronous = OFF requires the unsafe non-durable connection profile"))
          }
          let next_state = sync_set(connection, settings, value)
          return Ok(done(next_state.connection, next_state.settings, [], []))
      }
    },
    "journal_mode" => {
      if pragma.argument == null {
          let memory = is_memory_connection(connection)
          let text = journal_text(connection.journal, memory)
          return Ok(done(connection, settings, ["journal_mode"], [[value.SqlText(bytes.from_text(text))]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          let requested = journal_request_index(text)
          var next_connection = connection
          if requested >= 0 {
            if is_memory_connection(connection) {
              if requested == 2 {
                next_connection.journal = transaction.NoJournal
              } else if requested == 4 {
                next_connection.journal = transaction.MemoryJournal
              }
            } else {
              let target = journal_from_index(requested)
              if target == transaction.NoJournal and settings.durability != conn.UnsafeNonDurable {
                return Err(failure.DbError.Unsupported(feature: "journal mode", message: "unsupported: journal mode OFF requires the unsafe non-durable connection profile (PRAGMA journal_mode = OFF)"))
              }
              next_connection.journal = target
            }
          }
          let memory = is_memory_connection(connection)
          let result_text = journal_text(next_connection.journal, memory)
          return Ok(done(next_connection, settings, ["journal_mode"], [[value.SqlText(bytes.from_text(result_text))]]))
      }
    },
    "journal_size_limit" => {
      if pragma.argument == null {
          return Ok(done(connection, settings, ["journal_size_limit"], [[value.SqlInt(settings.journal_size_limit)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var limit = parse_i64(text) ?? 0
          if limit < -1 { limit = -1 }
          var next_settings = settings
          next_settings.journal_size_limit = limit
          return Ok(done(connection, next_settings, ["journal_size_limit"], [[value.SqlInt(limit)]]))
      }
    },
    "locking_mode" => {
      if pragma.argument == null {
          let text = if settings.locking_mode { "exclusive" } else { "normal" }
          return Ok(done(connection, settings, ["locking_mode"], [[value.SqlText(bytes.from_text(text))]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = ascii_lower(arg_text(argument)?)
          var next_settings = settings
          var result = if settings.locking_mode { "exclusive" } else { "normal" }
          if text == "exclusive" {
            next_settings.locking_mode = true
            result = if is_memory_connection(connection) { "exclusive" } else { "exclusive" }
          } else if text == "normal" {
            next_settings.locking_mode = false
            result = if is_memory_connection(connection) { "exclusive" } else { "normal" }
          }
          return Ok(done(connection, next_settings, ["locking_mode"], [[value.SqlText(bytes.from_text(result))]]))
      }
    },
    "wal_autocheckpoint" => {
      if pragma.argument == null {
          return Ok(done(connection, settings, ["wal_autocheckpoint"], [[value.SqlInt(settings.wal_autocheckpoint)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          let parsed = sqlite_atoi(text)
          var next_settings = settings
          if parsed > 0 {
            next_settings.wal_autocheckpoint = parsed
          } else {
            next_settings.wal_autocheckpoint = 0
          }
          return Ok(done(connection, next_settings, ["wal_autocheckpoint"], [[value.SqlInt(next_settings.wal_autocheckpoint)]]))
      }
    },
    "mmap_size" => {
      if pragma.argument == null {
          if is_memory_connection(connection) {
            return Ok(done(connection, settings, ["mmap_size"], []))
          } else {
            return Ok(done(connection, settings, ["mmap_size"], [[value.SqlInt(settings.mmap_size)]]))
          }
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          let parsed = parse_i64(text) ?? 0
          var next_settings = settings
          next_settings.mmap_size = parsed
          if is_memory_connection(connection) {
            return Ok(done(connection, next_settings, ["mmap_size"], []))
          } else {
            return Ok(done(connection, next_settings, ["mmap_size"], [[value.SqlInt(next_settings.mmap_size)]]))
          }
      }
    },
    "temp_store" => {
      if pragma.argument == null {
          return Ok(done(connection, settings, ["temp_store"], [[value.SqlInt(settings.temp_store)]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = arg_text(argument)?
          var next_settings = settings
          next_settings.temp_store = parse_temp_store(text)
          return Ok(done(connection, next_settings, [], []))
      }
    },
    "wal_checkpoint" => {
      var mode = "passive"
      if pragma.argument == null {
        ()
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = ascii_lower(arg_text(argument)?)
          if text == "full" or text == "restart" {
            return Err(unsupported_mode("wal_checkpoint", text))
          }
          if text == "truncate" {
            mode = "truncate"
          } else if text == "passive" {
            mode = "passive"
          } else if text == "noop" {
            mode = "noop"
          } else {
            mode = "passive"
          }
      }
      return Ok(done(connection, settings, ["busy", "log", "checkpointed"], [[value.SqlInt(0), value.SqlInt(-1), value.SqlInt(-1)]]))
    },
    "optimize" => return Ok(done(connection, settings, ["optimize"], [])),
    "table_info" => {
      if pragma.argument == null {
          return Ok(done(connection, settings, INFO_COLUMNS, []))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let name_text = arg_text(argument)?
          let data = table_columns_data(connection.snapshot, connection.limits, name_text, false)?
          return Ok(done(connection, settings, data.columns, data.rows))
      }
    },
    "table_xinfo" => {
      if pragma.argument == null {
          return Ok(done(connection, settings, XINFO_COLUMNS, []))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let name_text = arg_text(argument)?
          let data = table_columns_data(connection.snapshot, connection.limits, name_text, true)?
          return Ok(done(connection, settings, data.columns, data.rows))
      }
    },
    "integrity_check" => {
      let request = integrity_request(pragma.argument)?
      let rows = integrity_rows(connection, false, request.target, request.max_errors)?
      return Ok(done(connection, settings, ["integrity_check"], rows))
    },
    "quick_check" => {
      let request = integrity_request(pragma.argument)?
      let rows = integrity_rows(connection, true, request.target, request.max_errors)?
      return Ok(done(connection, settings, ["quick_check"], rows))
    },
    "foreign_key_check" => {
      var table_arg: Str? = null
      if pragma.argument == null {
        ()
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          table_arg = arg_text(argument)?
      }
      let rows = foreign_key_rows(connection, table_arg)?
      return Ok(done(connection, settings, ["table", "rowid", "parent", "fkid"], rows))
    },
    "database_list" => {
      var rows: List[List[value.Value]] = []
      var main_file = ""
      let path_opt = connection.snapshot.path
      if path_opt != null {
        let actual = path_opt ?? p"."
        main_file = actual.display()
      }
      rows += [[value.SqlInt(0), value.SqlText(bytes.from_text("main")), value.SqlText(bytes.from_text(main_file))]]
      var position = 2
      for item in connection.attached {
        rows += [[value.SqlInt(position), value.SqlText(bytes.from_text(item.name)), value.SqlText(b"")]]
        position += 1
      }
      return Ok(done(connection, settings, ["seq", "name", "file"], rows))
    },
    "encoding" => {
      if pragma.argument == null {
          return Ok(done(connection, settings, ["encoding"], [[value.SqlText(bytes.from_text("UTF-8"))]]))
      } else {
        let argument = pragma.argument ?? ast.Literal(value.SqlNull)
          let text = ascii_lower(arg_text(argument)?)
          if text == "utf-8" or text == "utf8" {
            return Ok(done(connection, settings, [], []))
          } else {
            Err(failure.DbError.Unsupported(feature: "PRAGMA encoding", message: "encoding " + text + " is not supported"))
          }
      }
    },
    else => Err(unsupported(name)),
  }
}
