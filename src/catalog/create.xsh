##! CREATE TABLE, INDEX, VIEW and TRIGGER over a snapshot: validates the statement, allocates roots, fills indexes, records sqlite_schema rows with SQLite's stored SQL text, creates automatic indexes and sqlite_sequence, raises the schema cookie and returns the next snapshot with its loaded schema. create_temp_view writes a temporary view into a temporary-database snapshot whose qualifier the engine validated.

use src.catalog.catalog
use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.schema
use src.contracts.transaction
use src.contracts.value
use src.contracts.relation
use src.fts.write as fts_write
use src.rel.query.functions as function_dispatch
use src.rel.row_expr as row_expr
use src.rel.value.affinity
use src.sql.token
use src.storage.codec.header
use src.storage.codec.ordering
use src.storage.codec.record
use src.storage.space
use src.storage.tree.index as tree_index
use src.storage.tree.index_write
use src.storage.tree.source
use src.storage.tree.table as tree_table
use src.storage.tree.table_write
use src.storage.tree.types as tree

## The updated snapshot and the schema loaded from it after a CREATE statement.
export type CreateResult = {snapshot: cpage.Snapshot, schema: schema.Schema}

## One CREATE TABLE AS SELECT column: its stored name and result affinity.
export type TableColumn = {name: Str, affinity: value.Affinity}

type Entry = {rowid: Int, kind: Str, name: Str, tbl_name: Str, root: Int, sql: Str?}
type KeySpec = {column: Int, expr: ast.Expr, collation: value.Collation, descending: Bool}
type KeyCandidate = {keys: List[KeySpec], origin: Str, column_level: Bool}
type Auto = {name: Str, keys: List[KeySpec], synthetic: Bool, origin: Str}
type KeyPlan = {candidates: List[KeyCandidate], pk_count: Int, pk_candidate: KeyCandidate?}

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

pure max_payload(limits: transaction.Limits) -> Int {
  limits.value_bytes + limits.sql_bytes + 4096
}

pure decode_schema_text(data: Bytes, what: Str) -> Result[Str, failure.DbError] {
  match data.utf8() {
    Ok(text) => Ok(text),
    Err(_) => Err(failure.DbError.Corrupt(page: 1, message: "malformed schema row: " + what + " is not valid UTF-8")),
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
    else => failure.DbError.Misuse(message: "unclassified create error"),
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

pure next_schema_rowid(entries: List[Entry]) -> Int {
  var largest = 0
  for entry in entries {
    if entry.rowid > largest {
      largest = entry.rowid
    }
  }
  largest + 1
}

pure find_named(entries: List[Entry], kinds: List[Str], name: Str) -> Entry? {
  let key = ascii_lower(name)
  var found: Entry? = null
  for entry in entries {
    if found == null and ascii_lower(entry.name) == key {
      for kind in kinds {
        if entry.kind == kind {
          let hit: Entry? = entry
          found = hit
        }
      }
    }
  }
  found
}

pure find_relation(entries: List[Entry], name: Str) -> Entry? {
  find_named(entries, ["table", "view", "index"], name)
}

pure has_sequence_table(entries: List[Entry]) -> Bool {
  for entry in entries {
    if entry.kind == "table" and ascii_lower(entry.name) == "sqlite_sequence" {
      return true
    }
  }
  false
}

pure check_reserved(name: Str) -> Result[Unit, failure.DbError] {
  if ascii_lower(name).starts_with("sqlite_") {
    Err(failure.DbError.Sql(message: "object name reserved for internal use: " + name))
  } else {
    Ok(())
  }
}

pure check_target_schema(schema_name: Str?, temporary: Bool, feature: Str) -> Result[Unit, failure.DbError] {
  if schema_name != null {
    let given = schema_name ?? ""
    let lower = ascii_lower(given)
    if lower == "main" {
      if temporary {
        return Err(failure.DbError.Unsupported(feature: feature, message: feature + " is not supported"))
      }
      Ok(())
    } else if lower == "temp" or lower == "temporary" {
      Err(failure.DbError.Unsupported(feature: feature, message: feature + " is not supported"))
    } else {
      Err(failure.DbError.Sql(message: "unknown database " + given))
    }
  } else if temporary {
    Err(failure.DbError.Unsupported(feature: feature, message: feature + " is not supported"))
  } else {
    Ok(())
  }
}

pure check_table_schema(schema_name: Str?, feature: Str) -> Result[Unit, failure.DbError] {
  if schema_name == null {
    Ok(())
  } else {
    let given = schema_name ?? ""
    let lower = ascii_lower(given)
    if lower == "main" {
      Ok(())
    } else if lower == "temp" or lower == "temporary" {
      Err(failure.DbError.Unsupported(feature: feature, message: feature + " is not supported"))
    } else {
      Err(failure.DbError.Sql(message: "unknown database " + given))
    }
  }
}

proc append_schema_row(snapshot: cpage.Snapshot, rowid: Int, kind: Str, name: Str, tbl_name: Str, root: Int, sql: Str?, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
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

proc finish_header(snapshot: cpage.Snapshot, set_format: Bool, limits: transaction.Limits) -> Result[cpage.Snapshot, failure.DbError] {
  let image = source.read_page(snapshot, 1)?
  if image.len() < 100 {
    return Err(failure.DbError.Corrupt(page: 1, message: "truncated database header"))
  }
  var fields = header.decode(image[..100])?
  fields.schema_cookie = (fields.schema_cookie + 1) % 4294967296
  if set_format and fields.schema_format == 0 {
    fields.schema_format = 4
    fields.text_encoding = 1
  }
  let prefix = header.encode(fields)?
  let merged = bytes.concat([prefix, image[100..]])
  space.put_page(snapshot, 1, merged, limits)
}

pure is_dot(tok: token.Tok) -> Bool {
  match tok.kind {
    token.Op => tok.text == ".",
    else => false,
  }
}

pure stored_statement_sql(text: Str, prefix: Str, object_keyword: Str) -> Result[Str, failure.DbError] {
  let toks = token.tokenize(text)
  if toks.len() == 0 or !token.is_keyword(toks[0], "create") {
    return Err(failure.DbError.Misuse(message: "statement text does not start with CREATE"))
  }
  var p = 1
  var skips = 0
  while skips < 2 and p < toks.len() {
    let tok = toks[p]
    if token.is_keyword(tok, "unique") or token.is_keyword(tok, "temp") or token.is_keyword(tok, "temporary") {
      p += 1
      skips += 1
    } else {
      skips = 2
    }
  }
  if p >= toks.len() or !token.is_keyword(toks[p], object_keyword) {
    return Err(failure.DbError.Misuse(message: "statement text does not name a CREATE " + object_keyword))
  }
  p += 1
  if p + 2 < toks.len() and token.is_keyword(toks[p], "if") and token.is_keyword(toks[p + 1], "not") and token.is_keyword(toks[p + 2], "exists") {
    p += 3
  }
  if p + 2 < toks.len() and is_dot(toks[p + 1]) {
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
  Ok(prefix + text.byte_slice(offset: name_start, length: last_end - name_start))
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

pure column_expr(name: Str) -> ast.Expr {
  ast.Column(ast.ColumnRef(schema: null, table: null, name: name, double_quoted: false))
}

pure column_position(columns: List[schema.Column], name: Str) -> Int? {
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

pure build_columns(table_name: Str, defs: List[ast.ColumnDef]) -> Result[List[schema.Column], failure.DbError] {
  var columns: List[schema.Column] = []
  var seen: Map[Bool] = {}
  for item in defs {
    if item.generated != null {
      return Err(failure.DbError.Unsupported(feature: "generated column", message: f"generated column {item.name} is not supported"))
    }
    let key = ascii_lower(item.name)
    match seen.get(key) {
      Ok(_) => { return Err(failure.DbError.Sql(message: "duplicate column name: " + item.name)) },
      Err(_) => {},
    }
    seen[key] = true
    let normalized = normalize_declared_type(item.declared_type)
    let type_text = normalized ?? ""
    let col_affinity = affinity.affinity_from_declared_type(bytes.from_text(type_text))
    var col_collation = value.Binary
    if item.collation != null {
      let coll_name = item.collation ?? ""
      col_collation = collation_from_name(coll_name)?
    }
    let updated = ast.ColumnDef(name: item.name, declared_type: normalized, primary_key: item.primary_key, primary_key_descending: item.primary_key_descending, primary_key_conflict: item.primary_key_conflict, autoincrement: item.autoincrement, not_null: item.not_null, not_null_conflict: item.not_null_conflict, unique: item.unique, unique_conflict: item.unique_conflict, default_value: item.default_value, default_text: item.default_text, collation: item.collation, checks: item.checks, references: item.references, generated: item.generated)
    columns += [schema.Column(definition: updated, affinity: col_affinity, collation: col_collation, hidden: false)]
  }
  Ok(columns)
}

pure pk_alias_like(keys: List[KeySpec], column_level: Bool, columns: List[schema.Column]) -> Bool {
  if keys.len() != 1 {
    return false
  }
  let pos = keys[0].column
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

pure resolve_constraint_keys(indexed: List[ast.IndexedColumn], columns: List[schema.Column]) -> Result[List[KeySpec], failure.DbError] {
  var keys: List[KeySpec] = []
  for part in indexed {
    match part.expr {
      ast.Column(reference) => {
        if reference.schema != null or reference.table != null {
          let qualifier = reference.schema ?? (reference.table ?? "")
          return Err(failure.DbError.Sql(message: "no such column: " + qualifier + "." + reference.name))
        }
        let position = column_position(columns, reference.name)
        if position == null {
          return Err(failure.DbError.Sql(message: "no such column: " + reference.name))
        }
        let pos = position ?? 0
        let col = columns[pos]
        var collation = col.collation
        if part.collation != null {
          let name = part.collation ?? ""
          collation = collation_from_name(name)?
        }
        keys += [KeySpec(column: pos, expr: part.expr, collation: collation, descending: part.descending)]
      },
      else => { return Err(failure.DbError.Sql(message: "expressions prohibited in PRIMARY KEY and UNIQUE constraints")) },
    }
  }
  Ok(keys)
}

pure table_constraint_tokens(sql_text: Str) -> List[Int] {
  let toks = token.tokenize(sql_text)
  var open_index = -1
  var i = 0
  while i < toks.len() and open_index < 0 {
    let tok = toks[i]
    match tok.kind {
      token.Op => if tok.text == "(" { open_index = i },
      else => {},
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
      },
      else => {},
    }
    if is_close or is_comma {
      let first_tok = toks[seg_start]
      var table_constraint = false
      match first_tok.kind {
        token.Word => {
          table_constraint = token.is_keyword(first_tok, "constraint") or token.is_keyword(first_tok, "primary") or token.is_keyword(first_tok, "unique") or token.is_keyword(first_tok, "check") or token.is_keyword(first_tok, "foreign")
        },
        else => {},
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
            },
            token.Word => {
              if inner == 0 {
                if unique_pos < 0 and token.is_keyword(item, "unique") {
                  unique_pos = q
                }
                if primary_pos < 0 and token.is_keyword(item, "primary") {
                  primary_pos = q
                }
              }
            },
            else => {},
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

pure same_auto_signature(left: List[KeySpec], right: List[KeySpec]) -> Bool {
  if left.len() != right.len() {
    return false
  }
  for i in range(left.len()) {
    if left[i].column != right[i].column {
      return false
    }
    if left[i].collation != right[i].collation {
      return false
    }
  }
  true
}

pure duplicate_auto(autos: List[Auto], keys: List[KeySpec]) -> Int {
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

pure validate_check_expr(expr: ast.Expr, columns: List[schema.Column]) -> Result[Unit, failure.DbError] {
  match expr {
    ast.Literal(_) => Ok(()),
    ast.Boolean(_) => Ok(()),
    ast.Parameter(_) => Err(failure.DbError.Sql(message: "parameters prohibited in CHECK constraints")),
    ast.Column(reference) => {
      if reference.schema != null or reference.table != null {
        let qualifier = reference.schema ?? (reference.table ?? "")
        return Err(failure.DbError.Sql(message: "no such column: " + qualifier + "." + reference.name))
      }
      let position = column_position(columns, reference.name)
      if position == null {
        return Err(failure.DbError.Sql(message: "no such column: " + reference.name))
      }
      Ok(())
    },
    ast.Unary(_, inner) => validate_check_expr(inner, columns),
    ast.Binary(_, left, right) => {
      validate_check_expr(left, columns)?
      validate_check_expr(right, columns)
    },
    ast.Pattern(test) => {
      validate_check_expr(test.subject, columns)?
      validate_check_expr(test.pattern, columns)?
      if test.escape != null {
        let inner = test.escape ?? ast.Literal(value.SqlNull)
        validate_check_expr(inner, columns)?
      }
      Ok(())
    },
    ast.Between(test) => {
      validate_check_expr(test.subject, columns)?
      validate_check_expr(test.low, columns)?
      validate_check_expr(test.high, columns)
    },
    ast.In(test) => {
      validate_check_expr(test.subject, columns)?
      match test.source {
        ast.InList(items) => {
          for item in items {
            validate_check_expr(item, columns)?
          }
          Ok(())
        },
        ast.InSelect(_) => Err(failure.DbError.Sql(message: "subqueries prohibited in CHECK constraints")),
        ast.InTable(_) => Err(failure.DbError.Sql(message: "subqueries prohibited in CHECK constraints")),
      }
    },
    ast.Collate(inner, _) => validate_check_expr(inner, columns),
    ast.Cast(inner, _) => validate_check_expr(inner, columns),
    ast.Case(case_expr) => {
      if case_expr.subject != null {
        let subject = case_expr.subject ?? ast.Literal(value.SqlNull)
        validate_check_expr(subject, columns)?
      }
      for arm in case_expr.arms {
        validate_check_expr(arm.condition, columns)?
        validate_check_expr(arm.result, columns)?
      }
      if case_expr.otherwise != null {
        let other = case_expr.otherwise ?? ast.Literal(value.SqlNull)
        validate_check_expr(other, columns)?
      }
      Ok(())
    },
    ast.Function(call) => {
      if call.over != null {
        return Err(failure.DbError.Sql(message: "misuse of window function " + call.name + "()"))
      }
      for arg in call.args {
        validate_check_expr(arg, columns)?
      }
      for term in call.order_by {
        validate_check_expr(term.expr, columns)?
      }
      if call.filter != null {
        let filter = call.filter ?? ast.Literal(value.SqlNull)
        validate_check_expr(filter, columns)?
      }
      Ok(())
    },
    ast.Exists(_) => Err(failure.DbError.Sql(message: "subqueries prohibited in CHECK constraints")),
    ast.Scalar(_) => Err(failure.DbError.Sql(message: "subqueries prohibited in CHECK constraints")),
    ast.RowValue(items) => {
      for item in items {
        validate_check_expr(item, columns)?
      }
      Ok(())
    },
    ast.Raise(_, message_expr) => {
      if message_expr != null {
        let inner = message_expr ?? ast.Literal(value.SqlNull)
        validate_check_expr(inner, columns)?
      }
      Ok(())
    },
  }
}

const NON_DETERMINISTIC_FUNCTIONS: List[Str] = ["random", "randomblob"]

pure in_list(names: List[Str], name: Str) -> Bool {
  for item in names {
    if item == name { return true }
  }
  false
}

pure index_function_error(name: Str, context: Str, is_where: Bool) -> Result[Unit, failure.DbError] {
  let lower = ascii_lower(name)
  if in_list(NON_DETERMINISTIC_FUNCTIONS, lower) {
    if is_where {
      return Err(failure.DbError.Sql(message: f"non-deterministic functions prohibited in {context}"))
    }
    return Err(failure.DbError.Sql(message: f"non-deterministic functions prohibited in {context}"))
  }
  Ok(())
}

proc validate_index_expr(expr: ast.Expr, columns: List[schema.Column], context: Str, is_where: Bool) -> Result[Unit, failure.DbError] {
  match expr {
    ast.Literal(_) => Ok(()),
    ast.Boolean(_) => Ok(()),
    ast.Parameter(_) => Err(failure.DbError.Sql(message: f"parameters prohibited in {context}")),
    ast.Column(reference) => {
      if reference.schema != null or reference.table != null {
        let qualifier = reference.schema ?? (reference.table ?? "")
        return Err(failure.DbError.Sql(message: "no such column: " + qualifier + "." + reference.name))
      }
      let position = column_position(columns, reference.name)
      if position == null {
        return Err(failure.DbError.Sql(message: "no such column: " + reference.name))
      }
      Ok(())
    },
    ast.Unary(_, inner) => validate_index_expr(inner, columns, context, is_where),
    ast.Binary(_, left, right) => {
      validate_index_expr(left, columns, context, is_where)?
      validate_index_expr(right, columns, context, is_where)
    },
    ast.Pattern(test) => {
      validate_index_expr(test.subject, columns, context, is_where)?
      validate_index_expr(test.pattern, columns, context, is_where)?
      if test.escape != null {
        let inner = test.escape ?? ast.Literal(value.SqlNull)
        validate_index_expr(inner, columns, context, is_where)?
      }
      Ok(())
    },
    ast.Between(test) => {
      validate_index_expr(test.subject, columns, context, is_where)?
      validate_index_expr(test.low, columns, context, is_where)?
      validate_index_expr(test.high, columns, context, is_where)
    },
    ast.In(test) => {
      validate_index_expr(test.subject, columns, context, is_where)?
      match test.source {
        ast.InList(items) => {
          for item in items {
            validate_index_expr(item, columns, context, is_where)?
          }
          Ok(())
        },
        ast.InSelect(_) => Err(failure.DbError.Sql(message: f"subqueries prohibited in {context}")),
        ast.InTable(_) => Err(failure.DbError.Sql(message: f"subqueries prohibited in {context}")),
      }
    },
    ast.Collate(inner, _) => validate_index_expr(inner, columns, context, is_where),
    ast.Cast(inner, _) => validate_index_expr(inner, columns, context, is_where),
    ast.Case(case_expr) => {
      if case_expr.subject != null {
        validate_index_expr(case_expr.subject ?? ast.Literal(value.SqlNull), columns, context, is_where)?
      }
      for arm in case_expr.arms {
        validate_index_expr(arm.condition, columns, context, is_where)?
        validate_index_expr(arm.result, columns, context, is_where)?
      }
      if case_expr.otherwise != null {
        validate_index_expr(case_expr.otherwise ?? ast.Literal(value.SqlNull), columns, context, is_where)?
      }
      Ok(())
    },
    ast.Function(call) => {
      index_function_error(call.name, context, is_where)?
      for arg in call.args {
        validate_index_expr(arg, columns, context, is_where)?
      }
      for term in call.order_by {
        validate_index_expr(term.expr, columns, context, is_where)?
      }
      if call.filter != null {
        validate_index_expr(call.filter ?? ast.Literal(value.SqlNull), columns, context, is_where)?
      }
      let kind = function_dispatch.classify_call(call.name, call.args.len())
      match kind {
        function_dispatch.CallAggregate => Err(failure.DbError.Sql(message: f"misuse of aggregate function {call.name}()")),
        function_dispatch.CallWindow => Err(failure.DbError.Sql(message: f"misuse of window function {call.name}()")),
        else => {
          let _ = function_dispatch.check_call(call.name, call.args.len(), call.star, call.distinct, call.order_by.len() > 0, call.filter != null, call.over != null)?
          Ok(())
        },
      }
    },
    ast.Exists(_) => Err(failure.DbError.Sql(message: f"subqueries prohibited in {context}")),
    ast.Scalar(_) => Err(failure.DbError.Sql(message: f"subqueries prohibited in {context}")),
    ast.RowValue(items) => {
      for item in items {
        validate_index_expr(item, columns, context, is_where)?
      }
      Ok(())
    },
    ast.Raise(_, message_expr) => {
      if message_expr != null {
        validate_index_expr(message_expr ?? ast.Literal(value.SqlNull), columns, context, is_where)?
      }
      Ok(())
    },
  }
}

pure validate_checks(body: ast.TableBody, columns: List[schema.Column]) -> Result[Unit, failure.DbError] {
  for col in body.columns {
    for rule in col.checks {
      validate_check_expr(rule.expr, columns)?
    }
  }
  for rule in body.checks {
    validate_check_expr(rule.expr, columns)?
  }
  Ok(())
}

pure validate_strict(table_name: Str, columns: List[schema.Column]) -> Result[Unit, failure.DbError] {
  for col in columns {
    let declared = col.definition.declared_type
    if declared == null {
      return Err(failure.DbError.Sql(message: f"missing datatype for {table_name}.{col.definition.name}"))
    }
    let type_text = declared ?? ""
    match affinity.strict_type(bytes.from_text(type_text)) {
      Ok(_) => {},
      Err(_) => {
        return Err(failure.DbError.Sql(message: "unknown datatype for " + table_name + "." + col.definition.name + ": \"" + type_text + "\""))
      },
    }
  }
  Ok(())
}

pure build_key_plan(body: ast.TableBody, columns: List[schema.Column], sql_text: Str, table_name: Str, limits: transaction.Limits) -> Result[KeyPlan, failure.DbError] {
  var orders: List[Int] = []
  var has_both = false
  for col in columns {
    if col.definition.primary_key and col.definition.unique {
      has_both = true
    }
  }
  if has_both {
    orders = table_constraint_tokens(sql_text)
  }
  var candidates: List[KeyCandidate] = []
  var delayed: List[KeyCandidate] = []
  var pk_count = 0
  var pk_candidate: KeyCandidate? = null
  var pk_seen = false
  for i in range(columns.len()) {
    let col = columns[i]
    let def = col.definition
    let unique_before = i < orders.len() and orders[i] == 1
    if def.primary_key {
      if pk_seen {
        return Err(failure.DbError.Sql(message: "table \"" + table_name + "\" has more than one primary key"))
      }
      pk_seen = true
      if def.autoincrement {
        let type_text = def.declared_type ?? ""
        if ascii_lower(type_text) != "integer" or def.primary_key_descending {
          return Err(failure.DbError.Sql(message: "AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY"))
        }
      }
      if !def.unique or !unique_before {
        let key = KeySpec(column: i, expr: column_expr(def.name), collation: col.collation, descending: def.primary_key_descending)
        let candidate = KeyCandidate(keys: [key], origin: "pk", column_level: true)
        if body.without_rowid and pk_alias_like(candidate.keys, true, columns) {
          delayed += [candidate]
        } else {
          candidates += [candidate]
        }
        pk_count += 1
        pk_candidate = candidate
      }
    }
    if def.unique {
      let key = KeySpec(column: i, expr: column_expr(def.name), collation: col.collation, descending: false)
      candidates += [KeyCandidate(keys: [key], origin: "u", column_level: true)]
    }
    if def.primary_key and def.unique and unique_before {
      let key = KeySpec(column: i, expr: column_expr(def.name), collation: col.collation, descending: def.primary_key_descending)
      let candidate = KeyCandidate(keys: [key], origin: "pk", column_level: true)
      if body.without_rowid and pk_alias_like(candidate.keys, true, columns) {
        delayed += [candidate]
      } else {
        candidates += [candidate]
      }
      pk_count += 1
      pk_candidate = candidate
    }
  }
  for constraint in body.keys {
    if constraint.primary and pk_seen {
      return Err(failure.DbError.Sql(message: "table \"" + table_name + "\" has more than one primary key"))
    }
    if constraint.primary {
      pk_seen = true
    }
    let keys = resolve_constraint_keys(constraint.columns, columns)?
    if keys.len() > limits.columns {
      return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many index columns"))
    }
    let origin = if constraint.primary { "pk" } else { "u" }
    var candidate = KeyCandidate(keys: keys, origin: origin, column_level: false)
    if constraint.primary and body.without_rowid and pk_alias_like(keys, false, columns) {
      let pos = keys[0].column
      let adjusted = KeySpec(column: pos, expr: keys[0].expr, collation: columns[pos].collation, descending: keys[0].descending)
      candidate = KeyCandidate(keys: [adjusted], origin: "pk", column_level: false)
      delayed += [candidate]
    } else {
      candidates += [candidate]
    }
    if constraint.primary {
      pk_count += 1
      pk_candidate = candidate
    }
  }
  for candidate in delayed {
    candidates += [candidate]
  }
  Ok(KeyPlan(candidates: candidates, pk_count: pk_count, pk_candidate: pk_candidate))
}

pure rowid_alias_position(body: ast.TableBody, columns: List[schema.Column], plan: KeyPlan) -> Int? {
  if body.without_rowid or plan.pk_count != 1 or plan.pk_candidate == null {
    return null
  }
  let pk = plan.pk_candidate ?? KeyCandidate(keys: [], origin: "pk", column_level: false)
  if pk.keys.len() != 1 {
    return null
  }
  let only = pk.keys[0]
  let pos = only.column
  let type_text = columns[pos].definition.declared_type ?? ""
  if ascii_lower(type_text) != "integer" {
    return null
  }
  if pk.column_level and only.descending {
    return null
  }
  let hit: Int? = pos
  hit
}

pure derive_autos(table_name: Str, body: ast.TableBody, columns: List[schema.Column], plan: KeyPlan) -> Result[List[Auto], failure.DbError] {
  let rowid_alias = rowid_alias_position(body, columns, plan)
  var autos: List[Auto] = []
  var next_auto = 1
  for candidate in plan.candidates {
    let is_pk = candidate.origin == "pk"
    if is_pk and rowid_alias != null {
      continue
    }
    let duplicate = duplicate_auto(autos, candidate.keys)
    if duplicate >= 0 {
      if is_pk {
        let existing = autos[duplicate]
        let synthetic = if body.without_rowid { true } else { existing.synthetic }
        autos[duplicate] = Auto(name: existing.name, keys: existing.keys, synthetic: synthetic, origin: "pk")
      }
    } else {
      let synthetic = is_pk and body.without_rowid
      let auto_name = f"sqlite_autoindex_{table_name}_{next_auto}"
      next_auto += 1
      autos += [Auto(name: auto_name, keys: candidate.keys, synthetic: synthetic, origin: candidate.origin)]
    }
  }
  Ok(autos)
}

const SQLITE_KEYWORDS: List[Str] = [
  "abort", "action", "add", "after", "all", "alter", "always", "analyze", "and", "as", "asc", "attach",
  "autoincrement", "before", "begin", "between", "by", "cascade", "case", "cast", "check", "collate",
  "column", "commit", "conflict", "constraint", "create", "cross", "current", "current_date",
  "current_time", "current_timestamp", "database", "default", "deferrable", "deferred", "delete", "desc",
  "detach", "distinct", "do", "drop", "each", "else", "end", "escape", "except", "exclude", "exclusive",
  "exists", "explain", "fail", "filter", "first", "following", "for", "foreign", "from", "full",
  "generated", "glob", "group", "groups", "having", "if", "ignore", "immediate", "in", "index", "indexed",
  "initially", "inner", "insert", "instead", "intersect", "into", "is", "isnull", "join", "key", "last",
  "left", "like", "limit", "match", "materialized", "natural", "no", "not", "nothing", "notnull", "null",
  "nulls", "of", "offset", "on", "or", "order", "others", "outer", "over", "partition", "plan", "pragma",
  "preceding", "primary", "query", "raise", "range", "recursive", "references", "regexp", "reindex",
  "release", "rename", "replace", "restrict", "returning", "right", "rollback", "row", "rows", "savepoint",
  "select", "set", "table", "temp", "temporary", "then", "ties", "to", "transaction", "trigger",
  "unbounded", "union", "unique", "update", "using", "vacuum", "values", "view", "virtual", "when", "where",
  "window", "with", "without",
]

pure is_sqlite_keyword(lower: Str) -> Bool {
  for word in SQLITE_KEYWORDS {
    if word == lower { return true }
  }
  false
}

pure sqlite_ident_measure(name: Str) -> Int {
  var quotes = 0
  var index = 0
  while index < name.byte_len() {
    if (name.byte_at(index) ?? 0) == 34 { quotes += 1 }
    index += 1
  }
  name.byte_len() + quotes + 2
}

pure sqlite_ident(name: Str) -> Str {
  let n = name.byte_len()
  var plain = true
  var lower_codes: List[Int] = []
  var index = 0
  while index < n {
    let b = name.byte_at(index) ?? 0
    let digit = b >= 48 and b <= 57
    let upper = b >= 65 and b <= 90
    let lower = b >= 97 and b <= 122
    if digit and index == 0 { plain = false }
    if !(digit or upper or lower or b == 95) { plain = false }
    lower_codes += [if upper { b + 32 } else { b }]
    index += 1
  }
  if n == 0 { plain = false }
  if plain {
    let packed = bytes.from_ints(lower_codes) ?? b""
    let folded = packed.utf8() ?? name
    if is_sqlite_keyword(folded) { plain = false }
  }
  if plain { return name }
  "\"" + name.replace("\"", with: "\"\"") + "\""
}

pure ctas_type_suffix(column_affinity: value.Affinity) -> Str {
  match column_affinity {
    value.IntegerAffinity => " INT",
    value.TextAffinity => " TEXT",
    value.NumericAffinity => " NUM",
    value.RealAffinity => " REAL",
    else => "",
  }
}

pure ctas_stored_sql(table_name: Str, columns: List[TableColumn]) -> Str {
  var measure = sqlite_ident_measure(table_name)
  for column in columns {
    measure += sqlite_ident_measure(column.name) + 5
  }
  let separator = if measure < 50 { "," } else { ",\n  " }
  let lead = if measure < 50 { "" } else { "\n  " }
  let tail = if measure < 50 { ")" } else { "\n)" }
  var parts: List[Str] = []
  for column in columns {
    parts += [sqlite_ident(column.name) + ctas_type_suffix(column.affinity)]
  }
  "CREATE TABLE " + sqlite_ident(table_name) + "(" + lead + parts.join(separator) + tail
}

## Validates a CREATE TABLE AS SELECT target before its SELECT runs; true means IF NOT EXISTS skips creation.
export proc create_table_as_precheck(snapshot: cpage.Snapshot, stmt: ast.CreateTable, limits: transaction.Limits) -> Result[Bool, failure.DbError] {
  check_target_schema(stmt.name.schema, stmt.temporary, "temporary table")?
  check_reserved(stmt.name.name)?
  let writable = space.open(snapshot)?
  let entries = read_entries(writable, limits)?
  let table_name = stmt.name.name
  let existing = find_relation(entries, table_name)
  if existing != null {
    let hit = existing ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
    if hit.kind == "index" {
      return Err(failure.DbError.Sql(message: "there is already an index named " + table_name))
    }
    if stmt.if_not_exists {
      return Ok(true)
    }
    let existing_kind = if hit.kind == "view" { "view" } else { "table" }
    return Err(failure.DbError.Sql(message: existing_kind + " " + table_name + " already exists"))
  }
  Ok(false)
}

## Creates a table from SELECT result columns and rows with SQLite's stored SQL, stored types and per-column affinity.
export proc create_table_as(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.CreateTable, columns: List[TableColumn], rows: List[List[value.Value]], limits: transaction.Limits) -> Result[CreateResult, failure.DbError] {
  check_target_schema(stmt.name.schema, stmt.temporary, "temporary table")?
  check_reserved(stmt.name.name)?
  let writable = space.open(snapshot)?
  let before = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  let table_name = stmt.name.name
  let existing = find_relation(entries, table_name)
  if existing != null {
    let hit = existing ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
    if hit.kind == "index" {
      return Err(failure.DbError.Sql(message: "there is already an index named " + table_name))
    }
    if stmt.if_not_exists {
      return Ok(CreateResult(snapshot: snapshot, schema: before.schema))
    }
    let existing_kind = if hit.kind == "view" { "view" } else { "table" }
    return Err(failure.DbError.Sql(message: existing_kind + " " + table_name + " already exists"))
  }
  let stored_sql = ctas_stored_sql(table_name, columns)
  let table_root_alloc = table_write.create_root(writable, limits)?
  var current = table_root_alloc.snapshot
  let table_root = table_root_alloc.page
  var rowid = 1
  for row in rows {
    if row.len() != columns.len() {
      return Err(failure.DbError.Misuse(message: "create table as select row width does not match the column count"))
    }
    var stored: List[value.Value] = []
    var index = 0
    while index < columns.len() {
      stored += [affinity.apply_for_storage(columns[index].affinity, row[index])]
      index += 1
    }
    let encoded = record.encode(stored)?
    current = table_write.insert(current, table_root, rowid, encoded, limits)?
    rowid += 1
  }
  current = append_schema_row(current, next_schema_rowid(entries), "table", table_name, table_name, table_root, stored_sql, limits)?
  let next_snapshot = finish_header(current, true, limits)?
  let next_catalog = catalog.load_catalog(next_snapshot, limits)?
  Ok(CreateResult(snapshot: next_snapshot, schema: next_catalog.schema))
}

proc create_table(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.CreateTable, limits: transaction.Limits) -> Result[CreateResult, failure.DbError] {
  check_target_schema(stmt.name.schema, stmt.temporary, "temporary table")?
  check_reserved(stmt.name.name)?
  let body = match stmt.definition {
    ast.DefineColumns(columns) => columns,
    ast.DefineSelect(_) => {
      return Err(failure.DbError.Unsupported(feature: "create table as select", message: "CREATE TABLE AS SELECT is not supported"))
    },
  }
  let writable = space.open(snapshot)?
  let before = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  let table_name = stmt.name.name
  let existing = find_relation(entries, table_name)
  if existing != null {
    let hit = existing ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
    if hit.kind == "index" {
      return Err(failure.DbError.Sql(message: "there is already an index named " + table_name))
    }
    if stmt.if_not_exists {
      return Ok(CreateResult(snapshot: snapshot, schema: before.schema))
    }
    let existing_kind = if hit.kind == "view" { "view" } else { "table" }
    return Err(failure.DbError.Sql(message: existing_kind + " " + table_name + " already exists"))
  }
  let columns = build_columns(table_name, body.columns)?
  let plan = build_key_plan(body, columns, parsed.text, table_name, limits)?
  if plan.pk_count > 1 {
    return Err(failure.DbError.Sql(message: "table \"" + table_name + "\" has more than one primary key"))
  }
  if body.strict {
    validate_strict(table_name, columns)?
  }
  if body.without_rowid {
    for col in body.columns {
      if col.autoincrement {
        return Err(failure.DbError.Sql(message: "AUTOINCREMENT not allowed on WITHOUT ROWID tables"))
      }
    }
    if plan.pk_count == 0 {
      return Err(failure.DbError.Sql(message: "PRIMARY KEY missing on table " + table_name))
    }
  }
  validate_checks(body, columns)?
  let autos = derive_autos(table_name, body, columns, plan)?
  let rowid_alias = rowid_alias_position(body, columns, plan)
  let autoincrement = if rowid_alias == null {
    false
  } else {
    let pos = rowid_alias ?? 0
    columns[pos].definition.autoincrement
  }
  let stored_sql = stored_statement_sql(parsed.text, "CREATE TABLE ", "table")?
  var current = writable
  let table_root_alloc = if body.without_rowid {
    index_write.create_root(current, limits)?
  } else {
    table_write.create_root(current, limits)?
  }
  current = table_root_alloc.snapshot
  let table_root = table_root_alloc.page
  var auto_roots: List[Int] = []
  for auto in autos {
    if auto.synthetic {
      auto_roots += [table_root]
    } else {
      let allocated = index_write.create_root(current, limits)?
      current = allocated.snapshot
      auto_roots += [allocated.page]
    }
  }
  let make_sequence = autoincrement and !has_sequence_table(entries)
  var sequence_root = 0
  if make_sequence {
    let allocated = table_write.create_root(current, limits)?
    current = allocated.snapshot
    sequence_root = allocated.page
  }
  var rowid = next_schema_rowid(entries)
  current = append_schema_row(current, rowid, "table", table_name, table_name, table_root, stored_sql, limits)?
  rowid += 1
  for i in range(autos.len()) {
    let auto = autos[i]
    if auto.synthetic {
      continue
    }
    current = append_schema_row(current, rowid, "index", auto.name, table_name, auto_roots[i], null, limits)?
    rowid += 1
  }
  if make_sequence {
    current = append_schema_row(current, rowid, "table", "sqlite_sequence", "sqlite_sequence", sequence_root, "CREATE TABLE sqlite_sequence(name,seq)", limits)?
    rowid += 1
  }
  let next_snapshot = finish_header(current, true, limits)?
  let next_catalog = catalog.load_catalog(next_snapshot, limits)?
  Ok(CreateResult(snapshot: next_snapshot, schema: next_catalog.schema))
}

pure qualified_name(reference: ast.ColumnRef) -> Str {
  if reference.schema != null {
    let qualifier = reference.schema ?? ""
    qualifier + "." + reference.name
  } else if reference.table != null {
    let qualifier = reference.table ?? ""
    qualifier + "." + reference.name
  } else {
    reference.name
  }
}

pure find_or_missing_column(columns: List[schema.Column], reference: ast.ColumnRef) -> Result[Int, failure.DbError] {
  if reference.schema != null or reference.table != null {
    return Err(failure.DbError.Sql(message: "no such column: " + qualified_name(reference)))
  }
  let position = column_position(columns, reference.name)
  if position == null {
    return Err(failure.DbError.Sql(message: "no such column: " + reference.name))
  }
  Ok(position ?? 0)
}

pure find_primary_synthetic(table: schema.Table) -> Result[schema.Index, failure.DbError] {
  for candidate in table.indexes {
    if candidate.automatic and candidate.root_page == table.root_page {
      return Ok(candidate)
    }
  }
  Err(failure.DbError.Corrupt(page: table.root_page, message: f"WITHOUT ROWID table {table.name} has no primary key index"))
}

proc resolve_index_keys(table: schema.Table, stmt: ast.CreateIndex, limits: transaction.Limits) -> Result[List[schema.IndexKey], failure.DbError> {
  if stmt.columns.len() > limits.columns {
    return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many index columns"))
  }
  var keys: List[schema.IndexKey] = []
  for part in stmt.columns {
    var column_index: Int? = null
    var collation = value.Binary
    match part.expr {
      ast.Column(reference) => {
        let position = find_or_missing_column(table.columns, reference)?
        column_index = position
        collation = table.columns[position].collation
      },
      else => { validate_index_expr(part.expr, table.columns, "index expressions", false)? },
    }
    if part.collation != null {
      let name = part.collation ?? ""
      collation = collation_from_name(name)?
    }
    keys += [schema.IndexKey(column: column_index, expr: part.expr, collation: collation, descending: part.descending)]
  }
  Ok(keys)
}

pure index_column_names(table: schema.Table, keys: List[schema.IndexKey]) -> Str {
  var parts: List[Str] = []
  for key in keys {
    let pos = key.column ?? 0
    parts += [table.name + "." + table.columns[pos].definition.name]
  }
  parts.join(", ")
}

pure compare_for_unique(existing: List[List[value.Value]], candidate_key: List[value.Value], parts: List[ordering.KeyPart]) -> Result[Bool, failure.DbError> {
  var lo = 0
  var hi = existing.len()
  while lo < hi {
    let mid = lo + (hi - lo) / 2
    let order = ordering.compare_index(existing[mid], candidate_key, parts, parts.len())?
    if order < 0 {
      lo = mid + 1
    } else if order > 0 {
      hi = mid
    } else {
      return Ok(false)
    }
  }
  Ok(true)
}

pure insert_unique_key(existing: List[List[value.Value]], candidate_key: List[value.Value], parts: List[ordering.KeyPart]) -> Result[List[List[value.Value]], failure.DbError> {
  var lo = 0
  var hi = existing.len()
  while lo < hi {
    let mid = lo + (hi - lo) / 2
    let order = ordering.compare_index(existing[mid], candidate_key, parts, parts.len())?
    if order < 0 {
      lo = mid + 1
    } else {
      hi = mid
    }
  }
  var out: List[List[value.Value]] = []
  for i in range(existing.len()) {
    if i == lo {
      out += [candidate_key]
    }
    out += [existing[i]]
  }
  if lo == existing.len() {
    out += [candidate_key]
  }
  Ok(out)
}

pure contains_null(values: List[value.Value], count: Int) -> Bool {
  for i in range(count) {
    match values[i] {
      value.SqlNull => return true,
      else => {},
    }
  }
  false
}

proc collect_table_rows(cat: catalog.Catalog, snapshot: cpage.Snapshot, name: Str, cap: Int) -> Result[List[schema.Row]] {
  let stream_value = catalog.table_rows(cat, snapshot, name, cap)?
  var collected: List[schema.Row] = []
  for row in stream_value {
    collected += [row]
  }
  Ok(collected)
}

proc create_index(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.CreateIndex, limits: transaction.Limits) -> Result[CreateResult, failure.DbError] {
  check_table_schema(stmt.name.schema, "temporary index")?
  let writable = space.open(snapshot)?
  let before = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  let table_key = ascii_lower(stmt.table)
  let relation = find_named(entries, ["table", "view"], stmt.table)
  if relation == null {
    return Err(failure.DbError.Sql(message: "no such table: main." + stmt.table))
  }
  let found_relation = relation ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
  if found_relation.kind == "view" {
    return Err(failure.DbError.Sql(message: "views may not be indexed"))
  }
  let table = match before.schema.tables.get(table_key) {
    Ok(resolved) => resolved,
    Err(_) => {
      match before.unsupported.get(table_key) {
        Ok(object) => { return Err(failure.DbError.Unsupported(feature: object.feature, message: object.message)) },
        Err(_) => { return Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: table {stmt.table} is missing from the catalog")) },
      }
    },
  }
  if ascii_lower(table.name).starts_with("sqlite_") {
    return Err(failure.DbError.Sql(message: "table " + table.name + " may not be indexed"))
  }
  if table.root_page == 0 {
    return Err(failure.DbError.Sql(message: "virtual tables may not be indexed"))
  }
  check_reserved(stmt.name.name)?
  let existing = find_relation(entries, stmt.name.name)
  if existing != null {
    let hit = existing ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
    if hit.kind == "index" {
      if stmt.if_not_exists {
        return Ok(CreateResult(snapshot: snapshot, schema: before.schema))
      }
      return Err(failure.DbError.Sql(message: "index " + stmt.name.name + " already exists"))
    } else {
      return Err(failure.DbError.Sql(message: "there is already a table named " + stmt.name.name))
    }
  }
  let keys = resolve_index_keys(table, stmt, limits)?
  if stmt.filter != null {
    validate_index_expr(stmt.filter ?? ast.Literal(value.SqlNull), table.columns, "partial index WHERE clauses", true)?
  }
  let stored_sql = stored_statement_sql(parsed.text, if stmt.unique { "CREATE UNIQUE INDEX " } else { "CREATE INDEX " }, "index")?
  let provisional = schema.Index(name: stmt.name.name, table: table.name, root_page: 0, unique: stmt.unique, automatic: false, keys: keys, filter: stmt.filter, sql: stored_sql)
  let full_parts = catalog.index_key_parts(table, provisional)?
  let cap = max_payload(limits)
  let rows = match collect_table_rows(before, writable, table.name, cap) {
    Ok(collected) => collected,
    Err(error) => { return Err(to_db_error(error)) },
  }
  let facts = relation.Facts(last_rowid: 0, changes: 0, total_changes: 0, now_ms: 0)
  var entries_values: List[List[value.Value]] = []
  let prefix_parts: List[ordering.KeyPart] = full_parts[..keys.len()]
  var unique_sorted: List[List[value.Value]] = []
  var has_expression_key = false
  for key in keys {
    if key.column == null { has_expression_key = true }
  }
  for row in rows {
    var applies = true
    match row_expr.index_applies(table, provisional, row.values, row.rowid, [], facts, limits) {
      Ok(flag) => { applies = flag },
      Err(error) => { return Err(error) },
    }
    if !applies { continue }
    let record_values = match row_expr.index_entry(table, provisional, row.values, row.rowid, [], facts, limits) {
      Ok(found) => found,
      Err(error) => { return Err(error) },
    }
    if record_values.len() != full_parts.len() {
      return Err(failure.DbError.Misuse(message: "index key parts do not match its columns"))
    }
    if stmt.unique {
      var key_values: List[value.Value] = []
      for i in range(keys.len()) {
        key_values += [record_values[i]]
      }
      if !contains_null(key_values, keys.len()) {
        let fresh = compare_for_unique(unique_sorted, key_values, prefix_parts)?
        if !fresh {
          let label = if has_expression_key { "index '" + stmt.name.name + "'" } else { index_column_names(table, keys) }
          return Err(failure.DbError.Constraint(kind: failure.UniqueConstraint, message: "UNIQUE constraint failed: " + label))
        }
        unique_sorted = insert_unique_key(unique_sorted, key_values, prefix_parts)?
      }
    }
    entries_values += [record_values]
  }
  var current = writable
  let allocated = index_write.create_root(current, limits)?
  current = allocated.snapshot
  let root = allocated.page
  var rowid = next_schema_rowid(entries)
  current = append_schema_row(current, rowid, "index", stmt.name.name, table.name, root, stored_sql, limits)?
  for values in entries_values {
    current = index_write.insert(current, root, full_parts, values, limits)?
  }
  let next_snapshot = finish_header(current, false, limits)?
  let next_catalog = catalog.load_catalog(next_snapshot, limits)?
  Ok(CreateResult(snapshot: next_snapshot, schema: next_catalog.schema))
}

## The outcome of a temporary CREATE VIEW: created is false when IF NOT EXISTS found an existing temporary view and left the snapshot unchanged.
export type TempViewOutcome = {created: Bool, snapshot: cpage.Snapshot, schema: schema.Schema}

proc create_view(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.CreateView, limits: transaction.Limits) -> Result[CreateResult, failure.DbError] {
  if parsed.parameter_names.len() > 0 {
    return Err(failure.DbError.Sql(message: "parameters are not allowed in views"))
  }
  check_target_schema(stmt.name.schema, stmt.temporary, "temporary view")?
  let outcome = view_write(snapshot, parsed, stmt, limits)?
  Ok(CreateResult(snapshot: outcome.snapshot, schema: outcome.schema))
}

## Applies one parsed temporary CREATE VIEW statement whose temporary qualifier the caller validated to the temporary-database snapshot, storing the view without its qualifier and reporting whether it was created.
export proc create_temp_view(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.CreateView, limits: transaction.Limits) -> Result[TempViewOutcome, failure.DbError] {
  if parsed.parameter_names.len() > 0 {
    return Err(failure.DbError.Sql(message: "parameters are not allowed in views"))
  }
  view_write(snapshot, parsed, stmt, limits)
}

proc view_write(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.CreateView, limits: transaction.Limits) -> Result[TempViewOutcome, failure.DbError] {
  check_reserved(stmt.name.name)?
  let writable = space.open(snapshot)?
  let before = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  let view_name = stmt.name.name
  let existing = find_relation(entries, view_name)
  if existing != null {
    let hit = existing ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
    if hit.kind == "index" {
      return Err(failure.DbError.Sql(message: "there is already an index named " + view_name))
    }
    if stmt.if_not_exists {
      return Ok(TempViewOutcome(created: false, snapshot: snapshot, schema: before.schema))
    }
    let existing_kind = if hit.kind == "view" { "view" } else { "table" }
    return Err(failure.DbError.Sql(message: existing_kind + " " + view_name + " already exists"))
  }
  let stored_sql = stored_statement_sql(parsed.text, "CREATE VIEW ", "view")?
  let rowid = next_schema_rowid(entries)
  let current = append_schema_row(writable, rowid, "view", view_name, view_name, 0, stored_sql, limits)?
  let next_snapshot = finish_header(current, true, limits)?
  let next_catalog = catalog.load_catalog(next_snapshot, limits)?
  Ok(TempViewOutcome(created: true, snapshot: next_snapshot, schema: next_catalog.schema))
}

proc trigger_table_is_view(table_name: Str, before: catalog.Catalog, entries: List[Entry]) -> Result[Bool, failure.DbError] {
  let found = find_named(entries, ["table", "view"], table_name)
  if found == null {
    return Err(failure.DbError.Sql(message: "no such table: main." + table_name))
  }
  let entry = found ?? Entry(rowid: 0, kind: "", name: "", tbl_name: "", root: 0, sql: null)
  if entry.kind == "view" {
    return Ok(true)
  }
  let key = ascii_lower(table_name)
  match before.schema.tables.get(key) {
    Ok(table) => if table.root_page == 0 {
      Err(failure.DbError.Sql(message: "cannot create triggers on virtual tables"))
    } else {
      Ok(false)
    },
    Err(_) => {
      match before.unsupported.get(key) {
        Ok(object) => {
          if object.feature == "virtual table" {
            Err(failure.DbError.Sql(message: "cannot create triggers on virtual tables"))
          } else {
            Err(failure.DbError.Unsupported(feature: object.feature, message: object.message))
          }
        },
        Err(_) => Err(failure.DbError.Corrupt(page: 1, message: f"malformed schema row: table {table_name} is missing from the catalog")),
      }
    },
  }
}

proc create_trigger(snapshot: cpage.Snapshot, parsed: ast.Parsed, stmt: ast.CreateTrigger, limits: transaction.Limits) -> Result[CreateResult, failure.DbError> {
  check_target_schema(stmt.name.schema, stmt.temporary, "temporary trigger")?
  check_table_schema(stmt.table.schema, "temporary trigger")?
  let writable = space.open(snapshot)?
  let before = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  let is_view = trigger_table_is_view(stmt.table.name, before, entries)?
  check_reserved(stmt.name.name)?
  let existing = find_named(entries, ["trigger"], stmt.name.name)
  if existing != null {
    if stmt.if_not_exists {
      return Ok(CreateResult(snapshot: snapshot, schema: before.schema))
    }
    return Err(failure.DbError.Sql(message: "trigger " + stmt.name.name + " already exists"))
  }
  if ascii_lower(stmt.table.name).starts_with("sqlite_") {
    return Err(failure.DbError.Sql(message: "cannot create trigger on system table"))
  }
  if is_view and stmt.time != ast.InsteadOf {
    let which = match stmt.time {
      ast.Before => "BEFORE",
      ast.After => "AFTER",
      ast.InsteadOf => "INSTEAD OF",
    }
    return Err(failure.DbError.Sql(message: f"cannot create {which} trigger on view: {stmt.table.name}"))
  }
  if !is_view and stmt.time == ast.InsteadOf {
    return Err(failure.DbError.Sql(message: "cannot create INSTEAD OF trigger on table: " + stmt.table.name))
  }
  let stored_sql = stored_statement_sql(parsed.text, "CREATE TRIGGER ", "trigger")?
  let rowid = next_schema_rowid(entries)
  let current = append_schema_row(writable, rowid, "trigger", stmt.name.name, stmt.table.name, 0, stored_sql, limits)?
  let next_snapshot = finish_header(current, false, limits)?
  let next_catalog = catalog.load_catalog(next_snapshot, limits)?
  Ok(CreateResult(snapshot: next_snapshot, schema: next_catalog.schema))
}

## Creates SQLite's sqlite_stat1(tbl,idx,stat) table when the snapshot has none and returns the next snapshot with its loaded schema. Used by ANALYZE before it clears and writes statistics.
export proc ensure_stat1(snapshot: cpage.Snapshot, limits: transaction.Limits) -> Result[CreateResult, failure.DbError] {
  let writable = space.open(snapshot)?
  let before = catalog.load_catalog(writable, limits)?
  let entries = read_entries(writable, limits)?
  let existing = find_named(entries, ["table"], "sqlite_stat1")
  if existing != null {
    return Ok(CreateResult(snapshot: snapshot, schema: before.schema))
  }
  let allocated = table_write.create_root(writable, limits)?
  var current = allocated.snapshot
  let rowid = next_schema_rowid(entries)
  current = append_schema_row(current, rowid, "table", "sqlite_stat1", "sqlite_stat1", allocated.page, "CREATE TABLE sqlite_stat1(tbl,idx,stat)", limits)?
  let next_snapshot = finish_header(current, true, limits)?
  let next_catalog = catalog.load_catalog(next_snapshot, limits)?
  Ok(CreateResult(snapshot: next_snapshot, schema: next_catalog.schema))
}

## Applies one parsed CREATE statement to a snapshot and returns the next snapshot and the loaded schema. Temporary objects, non-fts5 virtual tables and CREATE TABLE AS SELECT fail with Unsupported before any change.
export proc create(snapshot: cpage.Snapshot, parsed: ast.Parsed, limits: transaction.Limits) -> Result[CreateResult, failure.DbError] {
  match parsed.statement {
    ast.MakeTable(stmt) => create_table(snapshot, parsed, stmt, limits),
    ast.MakeIndex(stmt) => create_index(snapshot, parsed, stmt, limits),
    ast.MakeView(stmt) => create_view(snapshot, parsed, stmt, limits),
    ast.MakeTrigger(stmt) => create_trigger(snapshot, parsed, stmt, limits),
    ast.MakeVirtual(stmt) => {
      if ascii_lower(stmt.module_name) != "fts5" {
        return Err(failure.DbError.Unsupported(feature: "virtual table", message: "virtual table module " + stmt.module_name + " is not supported"))
      }
      let next_snapshot = fts_write.create_virtual(snapshot, stmt, parsed.text, limits)?
      let next_catalog = catalog.load_catalog(next_snapshot, limits)?
      Ok(CreateResult(snapshot: next_snapshot, schema: next_catalog.schema))
    },
    else => Err(failure.DbError.Misuse(message: "create expects a CREATE statement")),
  }
}
