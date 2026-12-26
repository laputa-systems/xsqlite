##! ANALYZE statistics: computes SQLite's sqlite_stat1 rows from the index B-trees of the target tables and indexes, creates sqlite_stat1 when absent, clears the rows an ANALYZE form replaces and inserts the fresh rows, matching SQLite's distinct-prefix averages and rounding; SQLite's optional sqlite_stat4 sampling table is not produced.

use src.catalog.catalog
use src.catalog.create
use src.contracts.ast
use src.contracts.connection as conn
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.sql.token
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.space
use src.storage.tree.index as tree_index
use src.storage.tree.source
use src.storage.tree.table as tree_table
use src.storage.tree.table_write
use src.storage.tree.types as tree

type AnalyzedSchema = {snapshot: cpage.Snapshot, schema: schema.Schema}
type LoadedSchema = {snapshot: cpage.Snapshot, catalog: catalog.Catalog}
type IndexRef = {table: schema.Table, index: schema.Index}
type StatRow = {rowid: Int, tbl: value.Value, idx: value.Value, stat: value.Value}
type NewStatRow = {tbl: Str, idx: Str?, stat: Str}
type IndexStat = {name: Str, stat: Str, rows: Int}

enum RowScope { ScopeAll, ScopeTable(Str), ScopeIndex(Str) }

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
    else => failure.DbError.Misuse(message: "unclassified stat error"),
  }
}

pure ascii_fold(text: Str) -> Str {
  var codes: List[Int] = []
  var index = 0
  let length = text.byte_len()
  while index < length {
    var byte = text.byte_at(index) ?? 0
    if byte >= 65 and byte <= 90 { byte += 32 }
    codes += [byte]
    index += 1
  }
  let packed = bytes.from_ints(codes) ?? b""
  packed.utf8() ?? text
}

pure max_payload(limits: transaction.Limits) -> Int {
  limits.value_bytes + limits.sql_bytes + 4096
}

pure is_system_table(name: Str) -> Bool {
  ascii_fold(name).starts_with("sqlite_")
}

pure synthetic_primary(table: schema.Table, index: schema.Index) -> Bool {
  table.body.without_rowid and index.automatic and index.root_page == table.root_page
}

pure find_index(schema_in: schema.Schema, name: Str) -> IndexRef? {
  let folded = ascii_fold(name)
  for key in schema_in.tables.keys() {
    match schema_in.tables.get(key) {
      Ok(table) => {
        for index in table.indexes {
          if !synthetic_primary(table, index) and ascii_fold(index.name) == folded {
            let found: IndexRef? = IndexRef(table: table, index: index)
            return found
          }
        }
      },
      Err(_) => {}
    }
  }
  null
}

pure find_table(schema_in: schema.Schema, name: Str) -> schema.Table? {
  match schema_in.tables.get(ascii_fold(name)) {
    Ok(table) => {
      let found: schema.Table? = table
      return found
    },
    Err(_) => { return null },
  }
}

pure first_unsupported_stat(cat: catalog.Catalog) -> failure.DbError? {
  for key in cat.unsupported.keys() {
    match cat.unsupported.get(key) {
      Ok(object) => {
        if object.kind == "table" or object.kind == "index" {
          let error: failure.DbError? = failure.DbError.Unsupported(feature: object.feature, message: object.message)
          return error
        }
      },
      Err(_) => {}
    }
  }
  null
}

pure row_matches(row: StatRow, scope: RowScope) -> Bool {
  match scope {
    ScopeAll => true,
    ScopeTable(name) => match row.tbl {
      value.SqlText(data) => data == bytes.from_text(name),
      else => false,
    },
    ScopeIndex(name) => match row.idx {
      value.SqlText(data) => data == bytes.from_text(name),
      else => false,
    },
  }
}

proc read_stat_rows(snapshot: cpage.Snapshot, root: Int, limits: transaction.Limits) -> Result[List[StatRow]] {
  var rows: List[StatRow] = []
  let cap = max_payload(limits)
  for item in tree_table.scan(snapshot, root, tree.Forward, null, cap) {
    let vals = record.decode(item.record)?
    if vals.len() != 3 {
      return Err(failure.DbError.Corrupt(page: root, message: f"malformed sqlite_stat1 row with {vals.len()} columns"))
    }
    rows += [StatRow(rowid: item.rowid, tbl: vals[0], idx: vals[1], stat: vals[2])]
  }
  Ok(rows)
}

proc write_stat_rows(snapshot: cpage.Snapshot, loaded: schema.Schema, scope: RowScope, new_rows: List[NewStatRow], limits: transaction.Limits) -> Result[cpage.Snapshot] {
  let table = match loaded.tables.get("sqlite_stat1") {
    Ok(found) => found,
    Err(_) => { return Err(failure.DbError.Corrupt(page: 1, message: "sqlite_stat1 is missing after ANALYZE created it")) },
  }
  let root = table.root_page
  let existing = read_stat_rows(snapshot, root, limits)?
  var removed: List[StatRow] = []
  var kept: List[StatRow] = []
  var max_rowid = 0
  for row in existing {
    if row_matches(row, scope) {
      removed += [row]
    } else {
      kept += [row]
      if row.rowid > max_rowid { max_rowid = row.rowid }
    }
  }
  var current = snapshot
  for row in removed {
    current = table_write.delete(current, root, row.rowid, limits)?
  }
  for row in new_rows {
    max_rowid += 1
    if max_rowid < 1 { max_rowid = 1 }
    let idx_value = if row.idx == null { value.SqlNull } else { value.SqlText(bytes.from_text(row.idx ?? "")) }
    let encoded = record.encode([
      value.SqlText(bytes.from_text(row.tbl)),
      idx_value,
      value.SqlText(bytes.from_text(row.stat)),
    ])?
    current = table_write.insert(current, root, max_rowid, encoded, limits)?
  }
  Ok(current)
}

proc count_table_rows(snapshot: cpage.Snapshot, table: schema.Table, limits: transaction.Limits) -> Result[Int] {
  if table.body.without_rowid or table.root_page == 0 {
    return Ok(0)
  }
  var count = 0
  let cap = max_payload(limits)
  for _row in tree_table.scan(snapshot, table.root_page, tree.Forward, null, cap) {
    count += 1
  }
  Ok(count)
}

proc index_stat(snapshot: cpage.Snapshot, table: schema.Table, index: schema.Index, limits: transaction.Limits) -> Result[IndexStat] {
  let parts = catalog.index_key_parts(table, index)?
  let nkeys = index.keys.len()
  var distinct: List[Int] = []
  for _i in range(nkeys) {
    distinct += [0]
  }
  var rows = 0
  var has_prev = false
  var prev: List[value.Value] = []
  let cap = max_payload(limits)
  for entry in tree_index.scan(snapshot, index.root_page, parts, tree.Forward, cap) {
    rows += 1
    if entry.values.len() < nkeys {
      return Err(failure.DbError.Corrupt(page: index.root_page, message: f"index {index.name} entry has {entry.values.len()} values, fewer than {nkeys} key columns"))
    }
    let keyvals = entry.values[..nkeys]
    if !has_prev {
      for i in range(nkeys) {
        distinct[i] = 1
      }
      has_prev = true
    } else {
      var diff = -1
      var i = 0
      while i < nkeys and diff < 0 {
        if ordering.compare_values(keyvals[i], prev[i], index.keys[i].collation) != 0 {
          diff = i
        }
        i += 1
      }
      if diff >= 0 {
        var k = diff
        while k < nkeys {
          distinct[k] += 1
          k += 1
        }
      }
    }
    prev = keyvals
  }
  var text = f"{rows}"
  for i in range(nkeys) {
    let denominator = distinct[i]
    var average = 0
    if rows > 0 and denominator > 0 {
      average = (rows + denominator - 1) / denominator
      if average == 2 and rows * 10 <= denominator * 11 {
        average = 1
      }
    }
    text = text + " " + f"{average}"
  }
  let name = if synthetic_primary(table, index) { table.name } else { index.name }
  Ok(IndexStat(name: name, stat: text, rows: rows))
}

proc table_stats(snapshot: cpage.Snapshot, table: schema.Table, limits: transaction.Limits) -> Result[List[NewStatRow]] {
  var rows: List[NewStatRow] = []
  if table.root_page == 0 or is_system_table(table.name) {
    return Ok(rows)
  }
  var need_table_count = true
  for index in table.indexes {
    if index.filter == null {
      need_table_count = false
    }
  }
  for index in table.indexes {
    let computed = index_stat(snapshot, table, index, limits)?
    if computed.rows > 0 or index.filter != null {
      rows += [NewStatRow(tbl: table.name, idx: computed.name, stat: computed.stat)]
    }
  }
  if need_table_count {
    let count = count_table_rows(snapshot, table, limits)?
    if count > 0 {
      let absent: Str? = null
      rows += [NewStatRow(tbl: table.name, idx: absent, stat: f"{count}")]
    }
  }
  Ok(rows)
}

proc all_tables_stats(snapshot: cpage.Snapshot, schema_in: schema.Schema, limits: transaction.Limits) -> Result[List[NewStatRow]] {
  var rows: List[NewStatRow] = []
  for key in schema_in.tables.keys() {
    match schema_in.tables.get(key) {
      Ok(table) => {
        let computed = table_stats(snapshot, table, limits)?
        for row in computed {
          rows += [row]
        }
      },
      Err(_) => {}
    }
  }
  Ok(rows)
}

proc ensure_and_load(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[LoadedSchema] {
  let ensured = create.ensure_stat1(snapshot, limits)?
  let loaded = catalog.load_catalog(ensured.snapshot, limits)?
  Ok(LoadedSchema(snapshot: ensured.snapshot, catalog: loaded))
}

pure unsupported_for_table(cat: catalog.Catalog, folded: Str) -> failure.DbError? {
  match cat.unsupported.get(folded) {
    Ok(object) => {
      if object.kind == "table" or object.kind == "index" {
        let error: failure.DbError? = failure.DbError.Unsupported(feature: object.feature, message: object.message)
        return error
      }
    },
    Err(_) => {}
  }
  null
}

proc analyze_schema(snapshot: cpage.Snapshot, schema_in: schema.Schema, target_name: Str?, display: Str, limits: transaction.Limits) -> Result[AnalyzedSchema] {
  let writable = space.open(snapshot)?
  let before = catalog.load_catalog(writable, limits)?
  if target_name == null {
    let unsupported = first_unsupported_stat(before)
    if unsupported != null {
      return Err(unsupported ?? failure.DbError.Misuse(message: "unsupported schema object for ANALYZE"))
    }
    let loaded = ensure_and_load(snapshot, limits)?
    let rows = all_tables_stats(loaded.snapshot, loaded.catalog.schema, limits)?
    let written = write_stat_rows(loaded.snapshot, loaded.catalog.schema, ScopeAll, rows, limits)?
    return Ok(AnalyzedSchema(snapshot: written, schema: loaded.catalog.schema))
  }
  let name = target_name ?? ""
  let folded = ascii_fold(name)
  let found_index = find_index(schema_in, name)
  if found_index != null {
    let reference = found_index ?? IndexRef(table: schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: ""), index: schema.Index(name: "", table: "", root_page: 0, unique: false, automatic: false, keys: [], filter: null, sql: null))
    let loaded = ensure_and_load(snapshot, limits)?
    let computed = index_stat(loaded.snapshot, reference.table, reference.index, limits)?
    var rows: List[NewStatRow] = []
    if computed.rows > 0 or reference.index.filter != null {
      rows += [NewStatRow(tbl: reference.table.name, idx: computed.name, stat: computed.stat)]
    }
    let written = write_stat_rows(loaded.snapshot, loaded.catalog.schema, ScopeIndex(reference.index.name), rows, limits)?
    return Ok(AnalyzedSchema(snapshot: written, schema: loaded.catalog.schema))
  }
  let found_table = find_table(schema_in, name)
  if found_table != null {
    let table = found_table ?? schema.Table(name: "", root_page: 0, columns: [], body: ast.TableBody(columns: [], keys: [], checks: [], foreign_keys: [], strict: false, without_rowid: false), rowid_alias: null, indexes: [], sql: "")
    let unsupported = unsupported_for_table(before, folded)
    if unsupported != null {
      return Err(unsupported ?? failure.DbError.Misuse(message: "unsupported table for ANALYZE"))
    }
    let loaded = ensure_and_load(snapshot, limits)?
    let rows = table_stats(loaded.snapshot, table, limits)?
    let written = write_stat_rows(loaded.snapshot, loaded.catalog.schema, ScopeTable(table.name), rows, limits)?
    return Ok(AnalyzedSchema(snapshot: written, schema: loaded.catalog.schema))
  }
  match schema_in.views.get(folded) {
    Ok(view) => {
      let loaded = ensure_and_load(snapshot, limits)?
      let rows: List[NewStatRow] = []
      let written = write_stat_rows(loaded.snapshot, loaded.catalog.schema, ScopeTable(view.name), rows, limits)?
      Ok(AnalyzedSchema(snapshot: written, schema: loaded.catalog.schema))
    },
    Err(_) => {
      match before.unsupported.get(folded) {
        Ok(object) => {
          if object.kind == "view" {
            let loaded = ensure_and_load(snapshot, limits)?
            let rows: List[NewStatRow] = []
            let written = write_stat_rows(loaded.snapshot, loaded.catalog.schema, ScopeTable(object.name), rows, limits)?
            Ok(AnalyzedSchema(snapshot: written, schema: loaded.catalog.schema))
          } else if object.kind == "table" or object.kind == "index" {
            Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
          } else {
            Err(failure.DbError.Sql(message: "no such table: " + display))
          }
        },
        Err(_) => Err(failure.DbError.Sql(message: "no such table: " + display)),
      }
    },
  }
}

proc update_attached(connection: conn.Connection, seq: Int, result: AnalyzedSchema) -> conn.Connection {
  var next = connection
  var updated: List[conn.AttachedDatabase] = []
  for entry in connection.attached {
    if entry.seq == seq {
      updated += [conn.AttachedDatabase(seq: entry.seq, name: entry.name, snapshot: result.snapshot, schema: result.schema)]
    } else {
      updated += [entry]
    }
  }
  next.attached = updated
  next
}

proc analyze_attached_all(connection: conn.Connection, limits: transaction.Limits) -> Result[conn.Connection] {
  var next = connection
  var updated: List[conn.AttachedDatabase] = []
  for entry in connection.attached {
    let result = analyze_schema(entry.snapshot, entry.schema, null, "", limits)?
    updated += [conn.AttachedDatabase(seq: entry.seq, name: entry.name, snapshot: result.snapshot, schema: result.schema)]
  }
  next.attached = updated
  Ok(next)
}

proc analyze_main_all(connection: conn.Connection, limits: transaction.Limits) -> Result[conn.Connection] {
  let result = analyze_schema(connection.snapshot, connection.schema, null, "", limits)?
  var next = connection
  next.snapshot = result.snapshot
  next.schema = result.schema
  Ok(next)
}

proc analyze_attached_named(connection: conn.Connection, seq: Int, display: Str, name: Str?, limits: transaction.Limits) -> Result[conn.Connection] {
  for entry in connection.attached {
    if entry.seq == seq {
      let result = analyze_schema(entry.snapshot, entry.schema, name, display, limits)?
      return Ok(update_attached(connection, seq, result))
    }
  }
  Err(failure.DbError.Sql(message: "unknown database " + display))
}

proc analyze_inner(connection: conn.Connection, target: ast.AnalyzeTarget, limits: transaction.Limits) -> Result[conn.Connection] {
  if target.schema != null {
    let schema_name = target.schema ?? ""
    let folded = ascii_fold(schema_name)
    let target_display = if target.name == null { "" } else { schema_name + "." + (target.name ?? "") }
    if folded == "main" {
      let result = analyze_schema(connection.snapshot, connection.schema, target.name, target_display, limits)?
      var next = connection
      next.snapshot = result.snapshot
      next.schema = result.schema
      return Ok(next)
    }
    if folded == "temp" or folded == "temporary" {
      return Err(failure.DbError.Unsupported(feature: "ANALYZE temp", message: "ANALYZE of the temp database is not supported"))
    }
    for entry in connection.attached {
      if ascii_fold(entry.name) == folded {
        return analyze_attached_named(connection, entry.seq, target_display, target.name, limits)
      }
    }
    return Err(failure.DbError.Sql(message: "unknown database " + schema_name))
  }
  if target.name == null {
    let main = analyze_main_all(connection, limits)?
    return analyze_attached_all(main, limits)
  }
  let name = target.name ?? ""
  let folded = ascii_fold(name)
  if folded == "main" {
    let main = analyze_main_all(connection, limits)?
    return analyze_attached_all(main, limits)
  }
  if folded == "temp" or folded == "temporary" {
    return Err(failure.DbError.Unsupported(feature: "ANALYZE temp", message: "ANALYZE of the temp database is not supported"))
  }
  for entry in connection.attached {
    if ascii_fold(entry.name) == folded {
      return analyze_attached_named(connection, entry.seq, name, null, limits)
    }
  }
  let result = analyze_schema(connection.snapshot, connection.schema, name, name, limits)?
  var next = connection
  next.snapshot = result.snapshot
  next.schema = result.schema
  Ok(next)
}

## Runs ANALYZE for one connection, choosing the main or attached schema by SQLite's name rules, and returns the connection with the analyzed snapshots and schemas.
export proc analyze(connection: conn.Connection, target: ast.AnalyzeTarget, limits: transaction.Limits) -> Result[conn.Connection, failure.DbError] {
  match analyze_inner(connection, target, limits) {
    Ok(next) => Ok(next),
    Err(error) => Err(to_db_error(error)),
  }
}
