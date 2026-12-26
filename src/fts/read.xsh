##! FTS5 index reader: loads shadow tables, parses MATCH expressions, evaluates matches and scores bm25.
# Format and query semantics follow SQLite 3.54.1 fts5_main.c, fts5_index.c and fts5_expr.c (public domain).

use src.catalog.catalog
use src.contracts.ast
use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.fts.format
use src.fts.tokenizer
use src.sql.parser
use src.storage.codec.record
use src.storage.tree.table as table_tree
use src.storage.tree.types as tree
use system

## One FTS5 column and whether it is excluded from the index.
export type Column = {name: Str, unindexed: Bool}

## One indexed row for a term: its rowid and encoded positions (column shifted 32 bits plus offset).
export type Posting = {rowid: Int, positions: List[Int]}

## One main-index term with its document postings in rowid order.
export type TermPostings = {term: Bytes, postings: List[Posting]}

## A loaded FTS5 index decoded from SQLite shadow tables.
export type Index = {
  name: Str,
  columns: List[Column],
  tokenizer: tokenizer.Tokenizer,
  structure: format.Structure,
  terms: List[TermPostings],
  term_lookup: Map[Int],
  docsize: Map[List[Int]],
  total_rows: Int,
  column_totals: List[Int],
  avgdl: Float,
  contracted: Bool,
}

## One phrase occurrence in a matched row.
export type Instance = {phrase: Int, column: Int, offset: Int}

## One matched row with its total token count and phrase instances.
export type Hit = {rowid: Int, tokens: Int, instances: List[Instance]}

## Per-phrase bm25 statistics: matched document count and inverse document frequency.
export type PhraseScore = {hits: Int, idf: Float}

## Result of a MATCH query: rows in rowid order, per-phrase scoring data, average document length, row count and whether bm25 contracts multiply-add.
export type Search = {hits: List[Hit], phrases: List[PhraseScore], avgdl: Float, rows: Int, contracted: Bool}

## The parsed FTS5 column list and tokenizer from a CREATE VIRTUAL TABLE argument list.
export type FtsConfig = {columns: List[Column], tokenizer: tokenizer.Tokenizer}

type VirtualRow = {name: Str, args: List[Str]}

type Gobble = {word: Str, next: Int}

type ArgParts = {name: Str, option: Bool, value: Str, has_value: Bool}

type DataParts = {structure: format.Structure, leaves: Map[Bytes], averages: Bytes}

type SlotSpec = {text: Bytes, prefix: Bool}

type ColFilter = {active: Bool, columns: List[Int]}

type PhraseSpec = {id: Int, terms: List[Int], caret: Bool}

type NearSpec = {phrases: List[PhraseSpec], distance: Int, columns: ColFilter}

enum QueryNode {
  Never,
  NearNode(NearSpec),
  AndNode(List[QueryNode]),
  OrNode(List[QueryNode]),
  NotNode(QueryNode, QueryNode),
}

type ParsedQuery = {root: QueryNode, phrase_count: Int, slots: List[SlotSpec]}

enum LexKind { LxOr, LxAnd, LxNot, LxString, LxColon, LxMinus, LxLcp, LxRcp, LxStar, LxLp, LxRp, LxComma, LxPlus, LxCaret, LxEof }

type Lexeme = {kind: LexKind, raw: Bytes}

type ParseCtx = {tokens: List[Lexeme], token_factory: tokenizer.Tokenizer, column_names: List[Str], limits: transaction.Limits}

type ParseState = {pos: Int, slots: List[SlotSpec], phrase_count: Int, depth: Int}

type PhraseResult = {state: ParseState, terms: List[Int], pos: Int}

type SlotAppend = {slots: List[SlotSpec], ids: List[Int]}

type AllocatedPhrase = {state: ParseState, phrase: PhraseSpec}

type PhraseAlloc = {state: ParseState, phrase: PhraseSpec, pos: Int}

type ColsetStep = {columns: List[Int], pos: Int}

type OperandStep = {state: ParseState, node: QueryNode, cnearset: Bool}

type TermBuild = {term: Bytes, rows: Map[List[Int]]}

type BuiltTerms = {terms: List[TermPostings], lookup: Map[Int]}

type PhraseInfo = {id: Int, terms: List[Int], caret: Bool, columns: ColFilter}

type PostingLookup = {present: Bool, positions: List[Int]}

type PhraseMatches = {phrase: Int, positions: List[Int]}

type RowEval = {matched: Bool, poslists: List[PhraseMatches]}

const MAX_TERM_BYTES = 32768
const POSITION_STRIDE = 4294967296
const PAGE_MASK = 2147483647
const LEAF_STRIDE = 137438953472
const NEAR_EOF = 4611686018427387904
const DEFAULT_NEAR = 10

pure corrupt(message: Str) -> failure.DbError {
  failure.DbError.Corrupt(page: 0, message: message)
}

pure schema_corrupt(message: Str) -> failure.DbError {
  failure.DbError.Corrupt(page: 1, message: message)
}

pure unsupported(feature: Str, message: Str) -> failure.DbError {
  failure.DbError.Unsupported(feature: feature, message: message)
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
    else => failure.DbError.Misuse(message: "unclassified error"),
  }
}

pure ascii_lower_byte(byte: Int) -> Int {
  if byte >= 65 and byte <= 90 { byte + 32 } else { byte }
}

pure ascii_lower_text(text: Str) -> Str {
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
  ascii_lower_text(left) == ascii_lower_text(right)
}

pure is_space_byte(byte: Int) -> Bool {
  byte == 32 or byte == 9 or byte == 10 or byte == 13
}

pure is_bareword_byte(byte: Int) -> Bool {
  if byte >= 128 { return true }
  if byte == 26 { return true }
  if byte >= 48 and byte <= 57 { return true }
  if byte >= 65 and byte <= 90 { return true }
  if byte >= 97 and byte <= 122 { return true }
  byte == 95
}

pure c_len_bytes(data: Bytes) -> Int {
  var i = 0
  let n = data.len()
  while i < n and (data.byte_at(i) ?? 0) != 0 {
    i += 1
  }
  i
}

pure dequote_bytes(data: Bytes) -> Bytes {
  if data.len() == 0 { return data }
  let first = data.byte_at(0) ?? 0
  if !(first == 34 or first == 39 or first == 96 or first == 91) { return data }
  let close = if first == 91 { 93 } else { first }
  var out: List[Int] = []
  var i = 1
  var done = false
  while i < data.len() and !done {
    let byte = data.byte_at(i) ?? 0
    if byte == close {
      if i + 1 < data.len() and (data.byte_at(i + 1) ?? 0) == close {
        out += [close]
        i += 2
      } else {
        i += 1
        done = true
      }
    } else {
      out += [byte]
      i += 1
    }
  }
  match bytes.from_ints(out) {
    Ok(result) => result,
    Err(_) => b"",
  }
}

pure dequote_text(text: Str) -> Str {
  dequote_bytes(bytes.from_text(text)).decode_lossy()
}

pure skip_spaces(text: Str, start: Int) -> Int {
  let n = text.byte_len()
  var pos = start
  while pos < n and (text.byte_at(pos) ?? 0) == 32 {
    pos += 1
  }
  pos
}

pure gobble_word(text: Str, start_in: Int, raw: Str) -> Result[Gobble, failure.DbError] {
  let n = text.byte_len()
  let start = skip_spaces(text, start_in)
  if start >= n {
    return Err(failure.DbError.Sql(message: "fts5: parse error in \"" + raw + "\""))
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
      return Err(failure.DbError.Sql(message: "fts5: parse error in \"" + raw + "\""))
    }
    let word = dequote_bytes(bytes.from_text(text.byte_slice(offset: start, length: i - start))).decode_lossy()
    return Ok(Gobble(word: word, next: i))
  }
  var j = start
  while j < n and is_bareword_byte(text.byte_at(j) ?? 0) {
    j += 1
  }
  if j == start {
    return Err(failure.DbError.Sql(message: "fts5: parse error in \"" + raw + "\""))
  }
  Ok(Gobble(word: text.byte_slice(offset: start, length: j - start), next: j))
}

pure parse_arg(raw: Str) -> Result[ArgParts, failure.DbError] {
  let n = raw.byte_len()
  let first = gobble_word(raw, 0, raw)?
  var pos = skip_spaces(raw, first.next)
  if pos < n and (raw.byte_at(pos) ?? 0) == 61 {
    pos = skip_spaces(raw, pos + 1)
    var value = ""
    var has_value = false
    if pos < n {
      let second = gobble_word(raw, pos, raw)?
      value = second.word
      has_value = true
      pos = skip_spaces(raw, second.next)
    }
    if pos != n {
      return Err(failure.DbError.Sql(message: "fts5: parse error in \"" + raw + "\""))
    }
    return Ok(ArgParts(name: first.word, option: true, value: value, has_value: has_value))
  }
  var value = ""
  var has_value = false
  if pos < n {
    let second = gobble_word(raw, pos, raw)?
    value = second.word
    has_value = true
    pos = skip_spaces(raw, second.next)
  }
  if pos != n {
    return Err(failure.DbError.Sql(message: "fts5: parse error in \"" + raw + "\""))
  }
  Ok(ArgParts(name: first.word, option: false, value: value, has_value: has_value))
}

pure parse_tokenize_spec(text: Str) -> Result[List[Str], failure.DbError] {
  var parts: List[Str] = []
  let n = text.byte_len()
  var pos = 0
  while true {
    pos = skip_spaces(text, pos)
    if pos >= n { break }
    let first = text.byte_at(pos) ?? 0
    if first == 39 {
      var i = pos + 1
      var closed = false
      while i < n and !closed {
        let byte = text.byte_at(i) ?? 0
        if byte == 39 {
          if i + 1 < n and (text.byte_at(i + 1) ?? 0) == 39 {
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
        return Err(failure.DbError.Sql(message: "parse error in tokenize directive"))
      }
      let raw = text.byte_slice(offset: pos, length: i - pos)
      parts += [dequote_bytes(bytes.from_text(raw)).decode_lossy()]
      pos = i
    } else if is_bareword_byte(first) {
      var j = pos + 1
      while j < n and is_bareword_byte(text.byte_at(j) ?? 0) {
        j += 1
      }
      parts += [text.byte_slice(offset: pos, length: j - pos)]
      pos = j
    } else {
      return Err(failure.DbError.Sql(message: "parse error in tokenize directive"))
    }
  }
  Ok(parts)
}

pure parse_flag_value(value: Str, name: Str) -> Result[Bool, failure.DbError] {
  if value == "0" { return Ok(false) }
  if value == "1" { return Ok(true) }
  Err(failure.DbError.Sql(message: "malformed " + name + "=... directive"))
}

## Parses and validates CREATE VIRTUAL TABLE fts5 arguments.
export pure parse_table_config(args: List[Str]) -> Result[FtsConfig, failure.DbError] {
  var columns: List[Column] = []
  var chosen = tokenizer.create("unicode61", [])?
  var tokenize_seen = false
  for raw in args {
    let parts = parse_arg(raw)?
    if parts.option {
      let key = ascii_lower_text(parts.name)
      if key == "tokenize" {
        if tokenize_seen {
          return Err(failure.DbError.Sql(message: "multiple tokenize=... directives"))
        }
        let spec = parse_tokenize_spec(parts.value)?
        if spec.len() == 0 {
          return Err(failure.DbError.Sql(message: "parse error in tokenize directive"))
        }
        chosen = tokenizer.create(spec[0], spec[1..])?
        tokenize_seen = true
      } else if key == "content" {
        if parts.value == "" {
          return Err(unsupported("fts5-contentless", "contentless fts5 tables are not supported"))
        }
        return Err(unsupported("fts5-external-content", "external content fts5 tables are not supported"))
      } else if key == "content_rowid" {
        return Err(unsupported("fts5-content-rowid", "content_rowid= is not supported"))
      } else if key == "columnsize" {
        let enabled = parse_flag_value(parts.value, "columnsize")?
        if !enabled {
          return Err(unsupported("fts5-columnsize", "columnsize=0 is not supported"))
        }
      } else if key == "detail" {
        let lower = ascii_lower_text(parts.value)
        if lower == "full" {
          ()
        } else if lower == "none" or lower == "columns" {
          return Err(unsupported("fts5-detail", "detail=" + lower + " is not supported"))
        } else {
          return Err(failure.DbError.Sql(message: "malformed detail=... directive"))
        }
      } else if key == "prefix" {
        return Err(unsupported("fts5-prefix", "prefix indexes are not supported"))
      } else if key == "locale" {
        let enabled = parse_flag_value(parts.value, "locale")?
        if enabled {
          return Err(unsupported("fts5-locale", "locale=1 is not supported"))
        }
      } else if key == "tokendata" {
        let enabled = parse_flag_value(parts.value, "tokendata")?
        if enabled {
          return Err(unsupported("fts5-tokendata", "tokendata=1 is not supported"))
        }
      } else if key == "contentless_delete" {
        let enabled = parse_flag_value(parts.value, "contentless_delete")?
        if enabled {
          return Err(unsupported("fts5-contentless", "contentless_delete=1 is not supported"))
        }
      } else if key == "contentless_unindexed" {
        let enabled = parse_flag_value(parts.value, "contentless_unindexed")?
        if enabled {
          return Err(unsupported("fts5-contentless", "contentless_unindexed=1 is not supported"))
        }
      } else if key == "insttoken" {
        let enabled = parse_flag_value(parts.value, "insttoken")?
        if enabled {
          return Err(unsupported("fts5-insttoken", "insttoken=1 is not supported"))
        }
      } else if key == "rank" {
        return Err(unsupported("fts5-rank", "rank= directives are not supported"))
      } else {
        return Err(failure.DbError.Sql(message: "unrecognized option: \"" + parts.name + "\""))
      }
    } else {
      let col_name = parts.name
      if ascii_eq_ci(col_name, "rowid") or ascii_eq_ci(col_name, "rank") {
        return Err(failure.DbError.Sql(message: "reserved fts5 column name: " + col_name))
      }
      var unindexed = false
      if parts.has_value {
        if ascii_eq_ci(parts.value, "unindexed") {
          unindexed = true
        } else {
          return Err(failure.DbError.Sql(message: "unrecognized column option: " + parts.value))
        }
      }
      for existing in columns {
        if ascii_eq_ci(existing.name, col_name) {
          return Err(failure.DbError.Sql(message: "duplicate column name: " + col_name))
        }
      }
      columns += [Column(name: col_name, unindexed: unindexed)]
    }
  }
  if columns.len() == 0 {
    return Err(failure.DbError.Sql(message: "fts5: table must have at least one column"))
  }
  Ok(FtsConfig(columns: columns, tokenizer: chosen))
}

pure schema_field_text(item: value.Value, field: Str) -> Result[Str, failure.DbError] {
  match item {
    value.SqlText(data) => match data.utf8() {
      Ok(text) => Ok(text),
      Err(_) => Err(schema_corrupt("malformed schema row: " + field + " is not valid UTF-8")),
    },
    else => Err(schema_corrupt("malformed schema row: " + field + " is not text")),
  }
}

pure blank_parsed() -> ast.Parsed {
  ast.Parsed(statement: ast.Commit, text: "", parameter_names: [], tail: "")
}

proc find_virtual(snapshot: cpage.Snapshot, table_name: Str, limits: transaction.Limits, max_payload: Int) -> Result[VirtualRow, failure.DbError] {
  if snapshot.page_count == 0 {
    return Err(failure.DbError.Sql(message: "no such table: " + table_name))
  }
  var found = false
  var found_name = ""
  var found_sql: Str? = null
  let scan_outcome = try {
    for item in table_tree.scan(snapshot, 1, tree.Forward, null, max_payload) {
      let vals = match record.decode(item.record) {
        Ok(decoded) => decoded,
        Err(failure.DbError.Corrupt {message, ..}) => { return Err(schema_corrupt("malformed schema row: " + message)) },
        Err(error) => { return Err(error) },
      }
      if vals.len() != 5 {
        return Err(schema_corrupt(f"malformed schema row: expected 5 fields, found {vals.len()}"))
      }
      let kind = schema_field_text(vals[0], "type")?
      let name = schema_field_text(vals[1], "name")?
      if kind == "table" and ascii_eq_ci(name, table_name) and !found {
        found = true
        found_name = name
        match vals[4] {
          value.SqlNull => { found_sql = null },
          value.SqlText(data) => match data.utf8() {
            Ok(sql_text) => { found_sql = sql_text },
            Err(_) => { return Err(schema_corrupt("malformed schema row: sql is not valid UTF-8")) },
          },
          else => { return Err(schema_corrupt("malformed schema row: sql is not text")) },
        }
      }
    }
    Ok(())
  }
  match scan_outcome {
    Ok(_) => (),
    Err(error) => { return Err(from_error(error)) },
  }
  if !found {
    return Err(failure.DbError.Sql(message: "no such table: " + table_name))
  }
  if found_sql == null {
    return Err(unsupported("fts5", "table " + table_name + " is not an fts5 virtual table"))
  }
  let sql_text = found_sql ?? ""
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
      Ok(VirtualRow(name: virtual.name.name, args: virtual.args))
    },
    else => Err(unsupported("fts5", "table " + found_name + " is not an fts5 virtual table")),
  }
}

proc shadow_root(cat: catalog.Catalog, name: Str) -> Result[Int, failure.DbError] {
  match cat.schema.tables.get(ascii_lower_text(name)) {
    Ok(table) => Ok(table.root_page),
    Err(_) => Err(schema_corrupt("fts5 shadow table " + name + " is missing")),
  }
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

proc read_config(cat: catalog.Catalog, snapshot: cpage.Snapshot, config_name: Str, max_payload: Int) -> Result[Unit, failure.DbError] {
  var version = -1
  var saw_version = false
  let read_outcome = try {
    for row in catalog.table_rows(cat, snapshot, config_name, max_payload)? {
      if row.values.len() != 2 {
        return Err(schema_corrupt("malformed fts5 config row"))
      }
      let key = match row.values[0] {
        value.SqlText(data) => data.decode_lossy(),
        else => { return Err(schema_corrupt("malformed fts5 config key")) },
      }
      let lower = ascii_lower_text(key)
      if lower == "version" {
        let parsed = config_int(row.values[1])
        if parsed == null {
          return Err(schema_corrupt("malformed fts5 config version"))
        }
        version = parsed ?? -1
        saw_version = true
      } else if lower == "pgsz" or lower == "hashsize" or lower == "automerge" or lower == "usermerge" or lower == "crisismerge" or lower == "deletemerge" {
        ()
      } else if lower == "rank" {
        return Err(unsupported("fts5-rank", "rank configuration is not supported"))
      } else if lower == "secure-delete" {
        let parsed = config_int(row.values[1])
        if parsed == null {
          return Err(schema_corrupt("malformed fts5 secure-delete setting"))
        }
        if (parsed ?? 0) != 0 {
          return Err(unsupported("fts5-secure-delete", "secure-delete is not supported"))
        }
      } else if lower == "insttoken" {
        let parsed = config_int(row.values[1])
        if parsed == null {
          return Err(schema_corrupt("malformed fts5 insttoken setting"))
        }
        if (parsed ?? 0) != 0 {
          return Err(unsupported("fts5-insttoken", "insttoken is not supported"))
        }
      } else {
        return Err(unsupported("fts5-config", "unknown fts5 config key " + key))
      }
    }
    Ok(())
  }
  match read_outcome {
    Ok(_) => (),
    Err(error) => { return Err(from_error(error)) },
  }
  if !saw_version {
    return Err(failure.DbError.Sql(message: "invalid fts5 file format (found 0, expected 4 or 5) - run 'rebuild'"))
  }
  if version != 4 {
    if version == 5 {
      return Err(unsupported("fts5-secure-delete", "fts5 version 5 indexes are not supported"))
    }
    return Err(failure.DbError.Sql(message: f"invalid fts5 file format (found {version}, expected 4 or 5) - run 'rebuild'"))
  }
  Ok(())
}

pure blob_value(item: value.Value) -> Result[Bytes, failure.DbError] {
  match item {
    value.SqlBlob(data) => Ok(data),
    value.SqlText(text) => Ok(text),
    else => Err(schema_corrupt("malformed fts5 shadow record: expected a blob")),
  }
}

pure int_value(item: value.Value) -> Result[Int, failure.DbError] {
  match item {
    value.SqlInt(number) => Ok(number),
    else => Err(schema_corrupt("malformed fts5 shadow record: expected an integer")),
  }
}

proc read_data(cat: catalog.Catalog, snapshot: cpage.Snapshot, data_name: Str, max_payload: Int) -> Result[DataParts, failure.DbError] {
  var structure: format.Structure? = null
  var averages: Bytes? = null
  var leaves: Map[Bytes] = {}
  var segments: Map[format.SegmentRange] = {}
  var leaf_counts: Map[Int] = {}
  let read_outcome = try {
    for row in catalog.table_rows(cat, snapshot, data_name, max_payload)? {
      if row.values.len() != 2 {
        return Err(schema_corrupt("malformed fts5 data row"))
      }
      let id = int_value(row.values[0])?
      let block = blob_value(row.values[1])?
      if id == 1 {
        averages = block
      } else if id == 10 {
        let decoded = format.decode_structure(block)?
        structure = decoded
        for level in decoded.levels {
          for seg in level.segments {
            segments[f"{seg.segid}"] = seg
          }
        }
      } else if structure != null and id >= LEAF_STRIDE {
        let low = id.word_and(LEAF_STRIDE - 1)
        if low < 2147483648 {
          let segid = id.word_shr(37)
          let pgno = low
          match segments.get(f"{segid}") {
            Ok(seg) => if pgno >= seg.first_page and pgno <= seg.last_page {
              leaves[f"{id}"] = block
              let key = f"{segid}"
              let previous = match leaf_counts.get(key) {
                Ok(count) => count,
                Err(_) => 0,
              }
              leaf_counts[key] = previous + 1
            },
            Err(_) => (),
          }
        }
      }
    }
    Ok(())
  }
  match read_outcome {
    Ok(_) => (),
    Err(error) => { return Err(from_error(error)) },
  }
  if structure == null {
    return Err(schema_corrupt("fts5 structure record is missing"))
  }
  if averages == null {
    return Err(schema_corrupt("fts5 averages record is missing"))
  }
  let decoded_structure = structure ?? format.Structure(cookie: 0, write_counter: 0, levels: [])
  for level in decoded_structure.levels {
    for seg in level.segments {
      if seg.first_page == 0 { continue }
      let expected = seg.last_page - seg.first_page + 1
      let present = match leaf_counts.get(f"{seg.segid}") {
        Ok(count) => count,
        Err(_) => 0,
      }
      if present != expected {
        return Err(schema_corrupt(f"fts5 segment {seg.segid} is missing leaf pages"))
      }
    }
  }
  Ok(DataParts(structure: decoded_structure, leaves: leaves, averages: averages ?? b""))
}

pure segments_newest_first(structure: format.Structure) -> List[format.SegmentRange] {
  var ordered: List[format.SegmentRange] = []
  for level in structure.levels {
    var index = level.segments.len() - 1
    while index >= 0 {
      ordered += [level.segments[index]]
      index -= 1
    }
  }
  ordered
}

pure parse_rowid_key(key: Str) -> Result[Int, failure.DbError] {
  match key.parse_int() {
    Ok(number) => Ok(number),
    Err(_) => Err(corrupt("fts5: invalid rowid key")),
  }
}

pure int_contains(items: List[Int], value: Int) -> Bool {
  for item in items {
    if item == value { return true }
  }
  false
}

pure filter_columns(positions: List[Int], columns: ColFilter) -> List[Int] {
  if !columns.active { return positions }
  var out: List[Int] = []
  for position in positions {
    let column = position / POSITION_STRIDE
    if int_contains(columns.columns, column) {
      out += [position]
    }
  }
  out
}

pure intersection(left: List[Int], right: List[Int]) -> List[Int] {
  var out: List[Int] = []
  for item in left {
    if int_contains(right, item) { out += [item] }
  }
  out
}

pure empty_filter() -> ColFilter {
  ColFilter(active: false, columns: [])
}

pure apply_filter(node: QueryNode, added: List[Int]) -> QueryNode {
  match node {
    Never => Never,
    NearNode(spec) => {
      let had_filter = spec.columns.active
      let merged = if had_filter {
        intersection(spec.columns.columns, added)
      } else {
        added
      }
      if had_filter and merged.len() == 0 {
        Never
      } else {
        NearNode(NearSpec(phrases: spec.phrases, distance: spec.distance, columns: ColFilter(active: true, columns: merged)))
      }
    },
    AndNode(children) => AndNode([apply_filter(child, added) for child in children]),
    OrNode(children) => OrNode([apply_filter(child, added) for child in children]),
    NotNode(left, right) => NotNode(apply_filter(left, added), apply_filter(right, added)),
  }
}

pure token_list(ctx: ParseCtx, pos: Int) -> Lexeme {
  if pos < ctx.tokens.len() {
    ctx.tokens[pos]
  } else {
    Lexeme(kind: LxEof, raw: b"")
  }
}

pure syntax_error_lexeme(token: Lexeme) -> failure.DbError {
  failure.DbError.Sql(message: "fts5: syntax error near \"" + token.raw.decode_lossy() + "\"")
}

pure dequote_query_bytes(raw: Bytes) -> Bytes {
  dequote_bytes(raw)
}

pure append_string_terms(ctx: ParseCtx, slots: List[SlotSpec], raw: Bytes, want_prefix: Bool) -> Result[SlotAppend, failure.DbError] {
  let content = dequote_query_bytes(raw)
  let tokens = tokenizer.tokenize(ctx.token_factory, content)
  var new_slots = slots
  var ids: List[Int] = []
  var index = 0
  while index < tokens.len() {
    let token = tokens[index]
    let text = if token.text.len() > MAX_TERM_BYTES { token.text[..MAX_TERM_BYTES] } else { token.text }
    let is_last = index == tokens.len() - 1
    let prefix = want_prefix and is_last
    let slot_id = new_slots.len()
    new_slots += [SlotSpec(text: text, prefix: prefix)]
    ids += [slot_id]
    index += 1
  }
  Ok(SlotAppend(slots: new_slots, ids: ids))
}

pure parse_phrase(ctx: ParseCtx, state_in: ParseState, pos_in: Int) -> Result[PhraseResult, failure.DbError] {
  let first = token_list(ctx, pos_in)
  if first.kind != LxString {
    return Err(syntax_error_lexeme(first))
  }
  var pos = pos_in + 1
  var want_prefix = false
  if token_list(ctx, pos).kind == LxStar {
    want_prefix = true
    pos += 1
  }
  var slots = state_in.slots
  var terms: List[Int] = []
  let added = append_string_terms(ctx, slots, first.raw, want_prefix)?
  slots = added.slots
  terms += added.ids
  var continuing = true
  while continuing {
    let plus = token_list(ctx, pos)
    if plus.kind != LxPlus {
      continuing = false
    } else {
      pos += 1
      let next = token_list(ctx, pos)
      if next.kind != LxString {
        return Err(syntax_error_lexeme(next))
      }
      pos += 1
      var next_prefix = false
      if token_list(ctx, pos).kind == LxStar {
        next_prefix = true
        pos += 1
      }
      let more = append_string_terms(ctx, slots, next.raw, next_prefix)?
      slots = more.slots
      terms += more.ids
    }
  }
  let updated = ParseState(pos: pos, slots: slots, phrase_count: state_in.phrase_count, depth: state_in.depth)
  Ok(PhraseResult(state: updated, terms: terms, pos: pos))
}

pure allocate_phrase(state_in: ParseState, terms: List[Int], caret: Bool) -> AllocatedPhrase {
  let id = state_in.phrase_count
  AllocatedPhrase(
    state: ParseState(pos: state_in.pos, slots: state_in.slots, phrase_count: id + 1, depth: state_in.depth),
    phrase: PhraseSpec(id: id, terms: terms, caret: caret),
  )
}

pure parse_phrase_spec(ctx: ParseCtx, state_in: ParseState, pos_in: Int, caret: Bool) -> Result[PhraseAlloc, failure.DbError] {
  let parsed = parse_phrase(ctx, state_in, pos_in)?
  let allocated = allocate_phrase(parsed.state, parsed.terms, caret)
  Ok(PhraseAlloc(state: allocated.state, phrase: allocated.phrase, pos: parsed.pos))
}

pure parse_near_call(ctx: ParseCtx, state_in: ParseState, name_raw: Bytes, pos_after_name: Int) -> Result[OperandStep, failure.DbError] {
  let lp = token_list(ctx, pos_after_name)
  if lp.kind != LxLp {
    return Err(syntax_error_lexeme(lp))
  }
  var pos = pos_after_name + 1
  var state = state_in
  var near_phrases: List[PhraseSpec] = []
  var parse_count = 0
  var parsing = true
  while parsing {
    let next = token_list(ctx, pos)
    if next.kind != LxString {
      parsing = false
    } else {
      let parsed = parse_phrase(ctx, state, pos)?
      state = parsed.state
      pos = parsed.pos
      parse_count += 1
      let allocated = allocate_phrase(state, parsed.terms, false)
      state = allocated.state
      let candidate = allocated.phrase
      if near_phrases.len() > 0 {
        let last = near_phrases[near_phrases.len() - 1]
        if candidate.terms.len() == 0 {
          ()
        } else if last.terms.len() == 0 {
          near_phrases[near_phrases.len() - 1] = candidate
        } else {
          near_phrases += [candidate]
        }
      } else {
        near_phrases += [candidate]
      }
    }
  }
  if parse_count == 0 {
    return Err(syntax_error_lexeme(token_list(ctx, pos)))
  }
  var distance = DEFAULT_NEAR
  if token_list(ctx, pos).kind == LxComma {
    pos += 1
    let distance_token = token_list(ctx, pos)
    if distance_token.kind != LxString {
      return Err(syntax_error_lexeme(distance_token))
    }
    let digits = distance_token.raw.decode_lossy()
    let byte_count = digits.byte_len()
    var n_near = 0
    var digit_index = 0
    while digit_index < byte_count {
      let byte = digits.byte_at(digit_index) ?? 0
      if byte < 48 or byte > 57 {
        return Err(failure.DbError.Sql(message: "expected integer, got \"" + digits + "\""))
      }
      if n_near < 214748363 {
        n_near = n_near * 10 + (byte - 48)
      }
      digit_index += 1
    }
    distance = n_near
    pos += 1
  }
  let rp = token_list(ctx, pos)
  if rp.kind != LxRp {
    return Err(syntax_error_lexeme(rp))
  }
  pos += 1
  if name_raw != b"NEAR" {
    return Err(failure.DbError.Sql(message: "fts5: syntax error near \"" + name_raw.decode_lossy() + "\""))
  }
  var has_empty = false
  for phrase in near_phrases {
    if phrase.terms.len() == 0 {
      has_empty = true
    }
  }
  let node = if has_empty {
    Never
  } else {
    NearNode(NearSpec(phrases: near_phrases, distance: distance, columns: empty_filter()))
  }
  Ok(OperandStep(state: ParseState(pos: pos, slots: state.slots, phrase_count: state.phrase_count, depth: state.depth), node: node, cnearset: true))
}

pure parse_colset(ctx: ParseCtx, pos_in: Int) -> Result[ColsetStep, failure.DbError] {
  var pos = pos_in
  var negate = false
  if token_list(ctx, pos).kind == LxMinus {
    negate = true
    pos += 1
  }
  var names: List[Int] = []
  let next = token_list(ctx, pos)
  if next.kind == LxLcp {
    pos += 1
    var reading = true
    while reading {
      let item = token_list(ctx, pos)
      if item.kind == LxString {
        let resolved = column_index(ctx, dequote_bytes(item.raw).decode_lossy())?
        if !int_contains(names, resolved) { names += [resolved] }
        pos += 1
      } else if item.kind == LxRcp {
        reading = false
      } else {
        return Err(syntax_error_lexeme(item))
      }
    }
    if names.len() == 0 {
      return Err(syntax_error_lexeme(token_list(ctx, pos)))
    }
    pos += 1
  } else if next.kind == LxString {
    let resolved = column_index(ctx, dequote_bytes(next.raw).decode_lossy())?
    names += [resolved]
    pos += 1
  } else {
    return Err(syntax_error_lexeme(next))
  }
  if negate {
    var inverted: List[Int] = []
    for index in range(ctx.column_names.len()) {
      if !int_contains(names, index) {
        inverted += [index]
      }
    }
    names = inverted
  }
  Ok(ColsetStep(columns: names, pos: pos))
}

pure column_index(ctx: ParseCtx, name: Str) -> Result[Int, failure.DbError] {
  for index in range(ctx.column_names.len()) {
    if ascii_eq_ci(ctx.column_names[index], name) {
      return Ok(index)
    }
  }
  Err(failure.DbError.Sql(message: "no such column: " + name))
}

pure parse_nearset_after_colon(ctx: ParseCtx, state_in: ParseState, pos_in: Int) -> Result[OperandStep, failure.DbError] {
  let token = token_list(ctx, pos_in)
  if token.kind == LxCaret {
    let phrase_token = token_list(ctx, pos_in + 1)
    if phrase_token.kind != LxString {
      return Err(syntax_error_lexeme(phrase_token))
    }
    let parsed = parse_phrase_spec(ctx, state_in, pos_in + 1, true)?
    let node = if parsed.phrase.terms.len() == 0 {
      Never
    } else {
      NearNode(NearSpec(phrases: [parsed.phrase], distance: DEFAULT_NEAR, columns: empty_filter()))
    }
    return Ok(OperandStep(state: parsed.state, node: node, cnearset: true))
  }
  if token.kind == LxString {
    if token_list(ctx, pos_in + 1).kind == LxLp {
      return parse_near_call(ctx, state_in, token.raw, pos_in + 1)
    }
    let parsed = parse_phrase_spec(ctx, state_in, pos_in, false)?
    let node = if parsed.phrase.terms.len() == 0 {
      Never
    } else {
      NearNode(NearSpec(phrases: [parsed.phrase], distance: DEFAULT_NEAR, columns: empty_filter()))
    }
    return Ok(OperandStep(state: parsed.state, node: node, cnearset: true))
  }
  Err(syntax_error_lexeme(token))
}

pure parse_operand(ctx: ParseCtx, state_in: ParseState, pos_in: Int) -> Result[OperandStep, failure.DbError] {
  let token = token_list(ctx, pos_in)
  if token.kind == LxLp {
    if state_in.depth + 1 > ctx.limits.expression_depth {
      return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "fts5 query exceeds the expression depth limit"))
    }
    let inner = parse_expr(ctx, ParseState(pos: pos_in + 1, slots: state_in.slots, phrase_count: state_in.phrase_count, depth: state_in.depth + 1))?
    let rp = token_list(ctx, inner.state.pos)
    if rp.kind != LxRp {
      return Err(syntax_error_lexeme(rp))
    }
    let restored = ParseState(pos: inner.state.pos + 1, slots: inner.state.slots, phrase_count: inner.state.phrase_count, depth: state_in.depth)
    return Ok(OperandStep(state: restored, node: inner.node, cnearset: false))
  }
  if token.kind == LxMinus or token.kind == LxLcp or (token.kind == LxString and token_list(ctx, pos_in + 1).kind == LxColon) {
    let colset = parse_colset(ctx, pos_in)?
    let colon = token_list(ctx, colset.pos)
    if colon.kind != LxColon {
      return Err(syntax_error_lexeme(colon))
    }
    let target = colset.pos + 1
    let after = token_list(ctx, target)
    if after.kind == LxLp {
      if state_in.depth + 1 > ctx.limits.expression_depth {
        return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "fts5 query exceeds the expression depth limit"))
      }
      let inner = parse_expr(ctx, ParseState(pos: target + 1, slots: state_in.slots, phrase_count: state_in.phrase_count, depth: state_in.depth + 1))?
      let rp = token_list(ctx, inner.state.pos)
      if rp.kind != LxRp {
        return Err(syntax_error_lexeme(rp))
      }
      let restored = ParseState(pos: inner.state.pos + 1, slots: inner.state.slots, phrase_count: inner.state.phrase_count, depth: state_in.depth)
      let filtered = apply_filter(inner.node, colset.columns)
      return Ok(OperandStep(state: restored, node: filtered, cnearset: false))
    }
    let parsed = parse_nearset_after_colon(ctx, state_in, target)?
    let filtered = apply_filter(parsed.node, colset.columns)
    return Ok(OperandStep(state: parsed.state, node: filtered, cnearset: true))
  }
  if token.kind == LxCaret {
    let phrase_token = token_list(ctx, pos_in + 1)
    if phrase_token.kind != LxString {
      return Err(syntax_error_lexeme(phrase_token))
    }
    let parsed = parse_phrase_spec(ctx, state_in, pos_in + 1, true)?
    let node = if parsed.phrase.terms.len() == 0 {
      Never
    } else {
      NearNode(NearSpec(phrases: [parsed.phrase], distance: DEFAULT_NEAR, columns: empty_filter()))
    }
    return Ok(OperandStep(state: parsed.state, node: node, cnearset: true))
  }
  if token.kind == LxString {
    if token_list(ctx, pos_in + 1).kind == LxLp {
      return parse_near_call(ctx, state_in, token.raw, pos_in + 1)
    }
    let parsed = parse_phrase_spec(ctx, state_in, pos_in, false)?
    let node = if parsed.phrase.terms.len() == 0 {
      Never
    } else {
      NearNode(NearSpec(phrases: [parsed.phrase], distance: DEFAULT_NEAR, columns: empty_filter()))
    }
    return Ok(OperandStep(state: parsed.state, node: node, cnearset: true))
  }
  Err(syntax_error_lexeme(token))
}

pure combine_and(left: QueryNode, right: QueryNode) -> QueryNode {
  var children: List[QueryNode] = []
  match left {
    AndNode(items) => { children += items },
    else => { children += [left] },
  }
  match right {
    AndNode(items) => { children += items },
    else => { children += [right] },
  }
  AndNode(children)
}

pure combine_or(left: QueryNode, right: QueryNode) -> QueryNode {
  var children: List[QueryNode] = []
  match left {
    OrNode(items) => { children += items },
    else => { children += [left] },
  }
  match right {
    OrNode(items) => { children += items },
    else => { children += [right] },
  }
  OrNode(children)
}

pure combine_implicit(left: QueryNode, right: QueryNode) -> QueryNode {
  match right {
    Never => left,
    else => match left {
      Never => right,
      else => combine_and(left, right),
    },
  }
}

pure parse_implicit(ctx: ParseCtx, state_in: ParseState) -> Result[OperandStep, failure.DbError] {
  let first = parse_operand(ctx, state_in, state_in.pos)?
  var state = first.state
  var node = first.node
  if !first.cnearset {
    return Ok(OperandStep(state: state, node: node, cnearset: false))
  }
  var continuing = true
  while continuing {
    let token = token_list(ctx, state.pos)
    let starts_cnearset = token.kind == LxString or token.kind == LxCaret or token.kind == LxMinus or token.kind == LxLcp
    if !starts_cnearset {
      continuing = false
    } else {
      let start_pos = state.pos
      let next = parse_operand(ctx, state, state.pos)?
      if !next.cnearset {
        return Err(syntax_error_lexeme(token_list(ctx, start_pos)))
      }
      state = next.state
      node = combine_implicit(node, next.node)
    }
  }
  Ok(OperandStep(state: state, node: node, cnearset: true))
}

pure parse_not(ctx: ParseCtx, state_in: ParseState) -> Result[OperandStep, failure.DbError] {
  let first = parse_implicit(ctx, state_in)?
  var state = first.state
  var node = first.node
  var continuing = true
  while continuing {
    if token_list(ctx, state.pos).kind == LxNot {
      state = ParseState(pos: state.pos + 1, slots: state.slots, phrase_count: state.phrase_count, depth: state.depth)
      let right = parse_implicit(ctx, state)?
      state = right.state
      node = NotNode(node, right.node)
    } else {
      continuing = false
    }
  }
  Ok(OperandStep(state: state, node: node, cnearset: false))
}

pure parse_and(ctx: ParseCtx, state_in: ParseState) -> Result[OperandStep, failure.DbError] {
  let first = parse_not(ctx, state_in)?
  var state = first.state
  var node = first.node
  var continuing = true
  while continuing {
    if token_list(ctx, state.pos).kind == LxAnd {
      state = ParseState(pos: state.pos + 1, slots: state.slots, phrase_count: state.phrase_count, depth: state.depth)
      let right = parse_not(ctx, state)?
      state = right.state
      node = combine_and(node, right.node)
    } else {
      continuing = false
    }
  }
  Ok(OperandStep(state: state, node: node, cnearset: false))
}

pure parse_expr(ctx: ParseCtx, state_in: ParseState) -> Result[OperandStep, failure.DbError] {
  let first = parse_and(ctx, state_in)?
  var state = first.state
  var node = first.node
  var continuing = true
  while continuing {
    if token_list(ctx, state.pos).kind == LxOr {
      state = ParseState(pos: state.pos + 1, slots: state.slots, phrase_count: state.phrase_count, depth: state.depth)
      let right = parse_and(ctx, state)?
      state = right.state
      node = combine_or(node, right.node)
    } else {
      continuing = false
    }
  }
  Ok(OperandStep(state: state, node: node, cnearset: false))
}

pure lex_query(query: Str) -> Result[List[Lexeme], failure.DbError] {
  let full = bytes.from_text(query)
  let n = c_len_bytes(full)
  var tokens: List[Lexeme] = []
  var i = 0
  while i < n {
    let byte = full.byte_at(i) ?? 0
    if is_space_byte(byte) {
      i += 1
    } else if byte == 40 {
      tokens += [Lexeme(kind: LxLp, raw: b"(")]
      i += 1
    } else if byte == 41 {
      tokens += [Lexeme(kind: LxRp, raw: b")")]
      i += 1
    } else if byte == 123 {
      tokens += [Lexeme(kind: LxLcp, raw: b"{")]
      i += 1
    } else if byte == 125 {
      tokens += [Lexeme(kind: LxRcp, raw: b"}")]
      i += 1
    } else if byte == 58 {
      tokens += [Lexeme(kind: LxColon, raw: b":")]
      i += 1
    } else if byte == 44 {
      tokens += [Lexeme(kind: LxComma, raw: b",")]
      i += 1
    } else if byte == 43 {
      tokens += [Lexeme(kind: LxPlus, raw: b"+")]
      i += 1
    } else if byte == 42 {
      tokens += [Lexeme(kind: LxStar, raw: b"*")]
      i += 1
    } else if byte == 45 {
      tokens += [Lexeme(kind: LxMinus, raw: b"-")]
      i += 1
    } else if byte == 94 {
      tokens += [Lexeme(kind: LxCaret, raw: b"^")]
      i += 1
    } else if byte == 34 {
      var j = i + 1
      var closed = false
      while j < n and !closed {
        if (full.byte_at(j) ?? 0) == 34 {
          if j + 1 < n and (full.byte_at(j + 1) ?? 0) == 34 {
            j += 2
          } else {
            j += 1
            closed = true
          }
        } else {
          j += 1
        }
      }
      if !closed {
        return Err(failure.DbError.Sql(message: "unterminated string"))
      }
      tokens += [Lexeme(kind: LxString, raw: full[i..j])]
      i = j
    } else if is_bareword_byte(byte) {
      var j = i + 1
      while j < n and is_bareword_byte(full.byte_at(j) ?? 0) {
        j += 1
      }
      let raw = full[i..j]
      var kind = LxString
      if raw == bytes.from_text("OR") {
        kind = LxOr
      } else if raw == bytes.from_text("NOT") {
        kind = LxNot
      } else if raw == bytes.from_text("AND") {
        kind = LxAnd
      }
      tokens += [Lexeme(kind: kind, raw: raw)]
      i = j
    } else {
      let char_text = match bytes.from_ints([byte]) {
        Ok(single) => single.decode_lossy(),
        Err(_) => "",
      }
      return Err(failure.DbError.Sql(message: "fts5: syntax error near \"" + char_text + "\""))
    }
  }
  tokens += [Lexeme(kind: LxEof, raw: b"")]
  Ok(tokens)
}

pure parse_query(index: Index, expression: Str, limits: transaction.Limits) -> Result[ParsedQuery, failure.DbError] {
  let tokens = lex_query(expression)?
  var names: List[Str] = []
  for column in index.columns {
    names += [column.name]
  }
  let ctx = ParseCtx(tokens: tokens, token_factory: index.tokenizer, column_names: names, limits: limits)
  let initial = ParseState(pos: 0, slots: [], phrase_count: 0, depth: 0)
  let parsed = parse_expr(ctx, initial)?
  let tail = token_list(ctx, parsed.state.pos)
  if tail.kind != LxEof {
    return Err(syntax_error_lexeme(tail))
  }
  Ok(ParsedQuery(root: parsed.node, phrase_count: parsed.state.phrase_count, slots: parsed.state.slots))
}

pure lookup_posting(postings: List[Posting], rowid: Int) -> PostingLookup {
  var low = 0
  var high = postings.len() - 1
  while low <= high {
    let middle = (low + high) / 2
    let posting = postings[middle]
    if posting.rowid == rowid {
      return PostingLookup(present: true, positions: posting.positions)
    }
    if posting.rowid < rowid {
      low = middle + 1
    } else {
      high = middle - 1
    }
  }
  PostingLookup(present: false, positions: [])
}

pure slot_positions(index: Index, slot_id: Int, sources: List[List[Int]], rowid: Int) -> List[Int] {
  var merged: List[Int] = []
  let source_list = sources[slot_id]
  for term_index in source_list {
    let found = lookup_posting(index.terms[term_index].postings, rowid)
    if found.present {
      merged += found.positions
    }
  }
  if source_list.len() > 1 {
    let ordered = merged |> sort()
    var unique: List[Int] = []
    for position in ordered {
      if unique.len() == 0 or unique[unique.len() - 1] != position {
        unique += [position]
      }
    }
    return unique
  }
  merged
}

pure phrase_match(lists: List[List[Int]]) -> List[Int] {
  let n = lists.len()
  var indices: List[Int] = []
  for i in range(n) {
    indices += [0]
  }
  var out: List[Int] = []
  var i_pos = lists[0][0]
  var running = true
  while running {
    var matched = true
    var i = 0
    while i < n and running {
      let adjusted = i_pos + i
      var searching = true
      while searching and running {
        let current = lists[i][indices[i]]
        if current < adjusted {
          if indices[i] + 1 < lists[i].len() {
            indices[i] = indices[i] + 1
          } else {
            running = false
          }
        } else {
          if current > adjusted {
            i_pos = current - i
            matched = false
          }
          searching = false
        }
      }
      i += 1
    }
    if !running { break }
    if matched {
      out += [i_pos]
      var j = 0
      while j < n and running {
        if indices[j] + 1 < lists[j].len() {
          indices[j] = indices[j] + 1
        } else {
          running = false
        }
        j += 1
      }
    }
  }
  out
}

pure phrase_positions_by(index: Index, terms: List[Int], caret: Bool, columns: ColFilter, sources: List[List[Int]], rowid: Int) -> List[Int] {
  if terms.len() == 0 { return [] }
  var term_lists: List[List[Int]] = []
  for slot_id in terms {
    let positions = filter_columns(slot_positions(index, slot_id, sources, rowid), columns)
    if positions.len() == 0 { return [] }
    term_lists += [positions]
  }
  let matched = if term_lists.len() == 1 { term_lists[0] } else { phrase_match(term_lists) }
  if !caret { return matched }
  var out: List[Int] = []
  for position in matched {
    if position.word_and(PAGE_MASK) == 0 {
      out += [position]
    }
  }
  out
}

pure trim_near(lists: List[List[Int]], term_counts: List[Int], distance: Int) -> List[List[Int]] {
  let n = lists.len()
  if n == 0 { return [] }
  if n == 1 { return lists }
  var indices: List[Int] = []
  var positions: List[Int] = []
  var lookahead: List[Int] = []
  for i in range(n) {
    indices += [0]
    positions += [0]
    lookahead += [0]
  }
  for i in range(n) {
    var step = 0
    while step < 2 {
      let previous_look = lookahead[i]
      positions[i] = previous_look
      if indices[i] < lists[i].len() {
        lookahead[i] = lists[i][indices[i]]
        indices[i] = indices[i] + 1
      } else {
        lookahead[i] = NEAR_EOF
      }
      step += 1
    }
  }
  var out: List[List[Int]] = []
  let empty_list: List[Int] = []
  for i in range(n) {
    out += [empty_list]
  }
  var finished = false
  while !finished {
    var i_max = positions[0]
    var matched = false
    while !matched and !finished {
      matched = true
      var i = 0
      while i < n and !finished {
        let i_min = i_max - term_counts[i] - distance
        if positions[i] < i_min or positions[i] > i_max {
          matched = false
          while positions[i] < i_min {
            positions[i] = lookahead[i]
            if indices[i] < lists[i].len() {
              lookahead[i] = lists[i][indices[i]]
              indices[i] = indices[i] + 1
            } else {
              lookahead[i] = NEAR_EOF
            }
            if positions[i] == NEAR_EOF {
              finished = true
            }
            if finished { break }
          }
          if finished { break }
          if positions[i] > i_max {
            i_max = positions[i]
          }
        }
        i += 1
      }
    }
    if finished { break }
    for j in range(n) {
      let current = positions[j]
      if out[j].len() == 0 or out[j][out[j].len() - 1] != current {
        out[j] += [current]
      }
    }
    var advance_index = 0
    var minimum_lookahead = lookahead[0]
    var k = 1
    while k < n {
      if lookahead[k] < minimum_lookahead {
        minimum_lookahead = lookahead[k]
        advance_index = k
      }
      k += 1
    }
    positions[advance_index] = lookahead[advance_index]
    if indices[advance_index] < lists[advance_index].len() {
      lookahead[advance_index] = lists[advance_index][indices[advance_index]]
      indices[advance_index] = indices[advance_index] + 1
    } else {
      lookahead[advance_index] = NEAR_EOF
    }
    if positions[advance_index] == NEAR_EOF {
      finished = true
    }
  }
  if out.len() > 0 and out[0].len() > 0 { return out }
  []
}

pure eval_node(node: QueryNode, index: Index, sources: List[List[Int]], rowid: Int) -> RowEval {
  match node {
    Never => RowEval(matched: false, poslists: []),
    NearNode(spec) => {
      if spec.phrases.len() == 0 {
        return RowEval(matched: false, poslists: [])
      }
      var per_phrase: List[List[Int]] = []
      for phrase in spec.phrases {
        let positions = phrase_positions_by(index, phrase.terms, phrase.caret, spec.columns, sources, rowid)
        if positions.len() == 0 {
          return RowEval(matched: false, poslists: [])
        }
        per_phrase += [positions]
      }
      if spec.phrases.len() == 1 {
        let only = per_phrase[0]
        return RowEval(matched: true, poslists: [PhraseMatches(phrase: spec.phrases[0].id, positions: only)])
      }
      var term_counts: List[Int] = []
      for phrase in spec.phrases {
        term_counts += [phrase.terms.len()]
      }
      let trimmed = trim_near(per_phrase, term_counts, spec.distance)
      if trimmed.len() == 0 {
        return RowEval(matched: false, poslists: [])
      }
      var out: List[PhraseMatches] = []
      for i in range(spec.phrases.len()) {
        out += [PhraseMatches(phrase: spec.phrases[i].id, positions: trimmed[i])]
      }
      RowEval(matched: true, poslists: out)
    },
    AndNode(children) => {
      var merged: List[PhraseMatches] = []
      for child in children {
        let result = eval_node(child, index, sources, rowid)
        if !result.matched {
          return RowEval(matched: false, poslists: [])
        }
        merged += result.poslists
      }
      RowEval(matched: true, poslists: merged)
    },
    OrNode(children) => {
      var any_matched = false
      var merged: List[PhraseMatches] = []
      for child in children {
        let result = eval_node(child, index, sources, rowid)
        if result.matched {
          any_matched = true
          merged += result.poslists
        }
      }
      RowEval(matched: any_matched, poslists: merged)
    },
    NotNode(left, right) => {
      let left_result = eval_node(left, index, sources, rowid)
      if !left_result.matched {
        return RowEval(matched: false, poslists: [])
      }
      let right_result = eval_node(right, index, sources, rowid)
      if right_result.matched {
        return RowEval(matched: false, poslists: [])
      }
      RowEval(matched: true, poslists: left_result.poslists)
    },
  }
}

pure collect_phrases(node: QueryNode, accumulated: List[PhraseInfo]) -> List[PhraseInfo] {
  match node {
    Never => accumulated,
    NearNode(spec) => {
      var out = accumulated
      for phrase in spec.phrases {
        out += [PhraseInfo(id: phrase.id, terms: phrase.terms, caret: phrase.caret, columns: spec.columns)]
      }
      out
    },
    AndNode(children) => {
      var out = accumulated
      for child in children {
        out = collect_phrases(child, out)
      }
      out
    },
    OrNode(children) => {
      var out = accumulated
      for child in children {
        out = collect_phrases(child, out)
      }
      out
    },
    NotNode(left, right) => {
      let with_left = collect_phrases(left, accumulated)
      collect_phrases(right, with_left)
    },
  }
}

pure resolve_slots(index: Index, slots: List[SlotSpec]) -> List[List[Int]] {
  var resolved: List[List[Int]] = []
  for slot in slots {
    var found: List[Int] = []
    if slot.prefix {
      for i in range(index.terms.len()) {
        if index.terms[i].term.starts_with(slot.text) {
          found += [i]
        }
      }
    } else {
      match index.term_lookup.get(slot.text.hex()) {
        Ok(term_index) => { found += [term_index] },
        Err(_) => (),
      }
    }
    resolved += [found]
  }
  resolved
}

pure phrase_row_count(index: Index, info: PhraseInfo, sources: List[List[Int]]) -> Int {
  if info.terms.len() == 0 { return 0 }
  let first_slot = info.terms[0]
  var candidates: List[Int] = []
  var seen: Map[Bool] = {}
  for term_index in sources[first_slot] {
    for posting in index.terms[term_index].postings {
      let key = f"{posting.rowid}"
      if seen.get(key) is Err(_) {
        seen[key] = true
        candidates += [posting.rowid]
      }
    }
  }
  var count = 0
  for rowid in candidates {
    let positions = phrase_positions_by(index, info.terms, info.caret, info.columns, sources, rowid)
    if positions.len() > 0 {
      count += 1
    }
  }
  count
}

pure row_tokens(index: Index, rowid: Int) -> Result[Int, failure.DbError] {
  let sizes = match index.docsize.get(f"{rowid}") {
    Ok(value) => value,
    Err(_) => { return Err(corrupt(f"fts5: missing docsize record for rowid {rowid}")) },
  }
  var total = 0
  for size in sizes {
    total += size
  }
  Ok(total)
}

pure special_query(expression: Str) -> Result[Search, failure.DbError] {
  let full = bytes.from_text(expression)
  var pos = 1
  let n = full.len()
  while pos < n and (full.byte_at(pos) ?? 0) == 32 {
    pos += 1
  }
  var end = pos
  while end < n and (full.byte_at(end) ?? 0) != 32 {
    end += 1
  }
  let name = full[pos..end].decode_lossy()
  if ascii_eq_ci(name, "reads") or ascii_eq_ci(name, "id") {
    return Err(unsupported("fts5-special-query", "special query " + name + " is not supported"))
  }
  Err(failure.DbError.Sql(message: "unknown special query: " + name))
}

## Runs a MATCH expression against a loaded index, returning matched rows and bm25 inputs in rowid order.
export pure search(index: Index, expression: Str, limits: transaction.Limits) -> Result[Search, failure.DbError] {
  let query_bytes = bytes.from_text(expression)
  if query_bytes.len() > 0 and (query_bytes.byte_at(0) ?? 0) == 42 {
    return special_query(expression)
  }
  let parsed = parse_query(index, expression, limits)?
  let sources = resolve_slots(index, parsed.slots)
  let phrase_infos = collect_phrases(parsed.root, [])
  var seen: Map[Bool] = {}
  var candidates: List[Int] = []
  for source_list in sources {
    for term_index in source_list {
      for posting in index.terms[term_index].postings {
        let key = f"{posting.rowid}"
        if seen.get(key) is Err(_) {
          seen[key] = true
          candidates += [posting.rowid]
        }
      }
    }
  }
  let ordered_rows = candidates |> sort()
  var hits: List[Hit] = []
  for rowid in ordered_rows {
    let evaluated = eval_node(parsed.root, index, sources, rowid)
    if evaluated.matched {
      let tokens = row_tokens(index, rowid)?
      var instances: List[Instance] = []
      for phrase_matches in evaluated.poslists {
        for position in phrase_matches.positions {
          instances += [Instance(phrase: phrase_matches.phrase, column: position / POSITION_STRIDE, offset: position.word_and(PAGE_MASK))]
        }
      }
      hits += [Hit(rowid: rowid, tokens: tokens, instances: instances)]
    }
  }
  var scores: List[PhraseScore] = []
  for _ in range(parsed.phrase_count) {
    scores += [PhraseScore(hits: 0, idf: 0.0)]
  }
  for info in phrase_infos {
    let n_hit = phrase_row_count(index, info, sources)
    let numerator = (index.total_rows - n_hit).float() + 0.5
    let denominator = n_hit.float() + 0.5
    var idf_value = 0.000001
    if numerator > 0.0 and denominator > 0.0 {
      idf_value = (numerator / denominator).ln()
    }
    if idf_value <= 0.0 {
      idf_value = 0.000001
    }
    if info.id >= 0 and info.id < scores.len() {
      scores[info.id] = PhraseScore(hits: n_hit, idf: idf_value)
    }
  }
  Ok(Search(hits: hits, phrases: scores, avgdl: index.avgdl, rows: index.total_rows, contracted: index.contracted))
}

## Runs a MATCH expression and returns only the matching rowids in ascending order.
export pure match_rows(index: Index, expression: Str, limits: transaction.Limits) -> Result[List[Int], failure.DbError] {
  let found = search(index, expression, limits)?
  var rowids: List[Int] = []
  for hit in found.hits {
    rowids += [hit.rowid]
  }
  Ok(rowids)
}

pure product_error(left: Float, right: Float, product: Float) -> Float {
  let splitter = 134217729.0
  let left_scaled = splitter * left
  let left_high = left_scaled - (left_scaled - left)
  let left_low = left - left_high
  let right_scaled = splitter * right
  let right_high = right_scaled - (right_scaled - right)
  let right_low = right - right_high
  (((left_high * right_high - product) + left_high * right_low + left_low * right_high) + left_low * right_low)
}

pure sum_error(left: Float, right: Float, sum: Float) -> Float {
  let rounded = sum - left
  (left - (sum - rounded)) + (right - rounded)
}

pure fused_add_product(left: Float, right: Float, addend: Float) -> Float {
  let product = left * right
  let product_err = product_error(left, right, product)
  let sum = product + addend
  let sum_err = sum_error(product, addend, sum)
  sum + (sum_err + product_err)
}

## Computes SQLite's bm25 score bits for one matched row and optional per-column weights, matching the oracle's contracted multiply-adds.
export pure bm25_score(result: Search, hit: Hit, weights: List[Float]) -> Float {
  var frequencies: List[Float] = []
  for _ in range(result.phrases.len()) {
    frequencies += [0.0]
  }
  for instance in hit.instances {
    let weight = if instance.column < weights.len() { weights[instance.column] } else { 1.0 }
    if instance.phrase >= 0 and instance.phrase < frequencies.len() {
      frequencies[instance.phrase] = frequencies[instance.phrase] + weight
    }
  }
  let k1 = 1.2
  let b = 0.75
  let document_tokens = hit.tokens.float()
  var score = 0.0
  for i in range(result.phrases.len()) {
    let frequency = frequencies[i]
    let idf_value = result.phrases[i].idf
    let inner = 1.0 - b + b * document_tokens / result.avgdl
    let numerator = frequency * (k1 + 1.0)
    if result.contracted {
      score = fused_add_product(idf_value, numerator / fused_add_product(k1, inner, frequency), score)
    } else {
      score = score + idf_value * (numerator / (frequency + k1 * inner))
    }
  }
  -1.0 * score
}

pure build_terms(parts: DataParts, columns: List[Column]) -> Result[BuiltTerms, failure.DbError] {
  var term_maps: Map[TermBuild] = {}
  let ordered = segments_newest_first(parts.structure)
  for seg in ordered {
    if seg.first_page == 0 { continue }
    let entries = format.decode_segment(seg.segid, seg.first_page, seg.last_page, parts.leaves, columns.len())?
    for entry in entries {
      if entry.term.len() == 0 {
        return Err(corrupt("fts5: empty term in segment"))
      }
      if (entry.term.byte_at(0) ?? 0) != 48 {
        return Err(corrupt("fts5: unexpected prefix-index term"))
      }
      let token = entry.term[1..]
      let term_key = token.hex()
      let row_key = f"{entry.rowid}"
      var build = match term_maps.get(term_key) {
        Ok(existing) => existing,
        Err(_) => TermBuild(term: token, rows: {}),
      }
      if build.rows.get(row_key) is Err(_) {
        build.rows[row_key] = entry.positions
      }
      term_maps[term_key] = build
    }
  }
  var terms: List[TermPostings] = []
  var lookup: Map[Int] = {}
  for {key: term_key, value: build} in term_maps {
    var postings: List[Posting] = []
    for {key: row_key, value: positions} in build.rows {
      if positions.len() > 0 {
        let rowid = parse_rowid_key(row_key)?
        postings += [Posting(rowid: rowid, positions: positions)]
      }
    }
    if postings.len() > 0 {
      let ordered_postings = postings |> sort-by .rowid
      let position = terms.len()
      terms += [TermPostings(term: build.term, postings: ordered_postings)]
      lookup[term_key] = position
    }
  }
  Ok(BuiltTerms(terms: terms, lookup: lookup))
}

proc read_docsize(cat: catalog.Catalog, snapshot: cpage.Snapshot, docsize_name: Str, max_payload: Int, column_count: Int) -> Result[Map[List[Int]], failure.DbError] {
  var sizes: Map[List[Int]] = {}
  let read_outcome = try {
    for row in catalog.table_rows(cat, snapshot, docsize_name, max_payload)? {
      if row.values.len() != 2 {
        return Err(schema_corrupt("malformed fts5 docsize row"))
      }
      let id = int_value(row.values[0])?
      let blob = blob_value(row.values[1])?
      let decoded = format.decode_docsize(blob, column_count)?
      sizes[f"{id}"] = decoded
    }
    Ok(())
  }
  match read_outcome {
    Ok(_) => (),
    Err(error) => { return Err(from_error(error)) },
  }
  Ok(sizes)
}

## Loads an FTS5 table's shadow tables from a snapshot into an in-memory index.
export proc open(snapshot: cpage.Snapshot, table_name: Str, limits: transaction.Limits) -> Result[Index, failure.DbError] {
  let max_payload = limits.sql_bytes + limits.value_bytes + 4096
  let virtual = find_virtual(snapshot, table_name, limits, max_payload)?
  let config = parse_table_config(virtual.args)?
  let cat = catalog.load_catalog(snapshot, limits)?
  let data_name = virtual.name + "_data"
  let docsize_name = virtual.name + "_docsize"
  let config_name = virtual.name + "_config"
  let content_name = virtual.name + "_content"
  let _ = shadow_root(cat, data_name)?
  let _ = shadow_root(cat, docsize_name)?
  let _ = shadow_root(cat, config_name)?
  let _ = shadow_root(cat, content_name)?
  read_config(cat, snapshot, config_name, max_payload)?
  let parts = read_data(cat, snapshot, data_name, max_payload)?
  let docsize = read_docsize(cat, snapshot, docsize_name, max_payload, config.columns.len())?
  let averages = format.decode_averages(parts.averages, config.columns.len())?
  let built = build_terms(parts, config.columns)?
  var token_total = 0
  for total in averages.column_totals {
    token_total += total
  }
  let avgdl = if averages.rows == 0 { 0.0 } else { token_total.float() / averages.rows.float() }
  let contracted = match system.uname() {
    Ok(identity) => {
      let machine = ascii_lower_text(identity.machine)
      machine.starts_with("arm64") or machine.starts_with("aarch64")
    },
    Err(_) => false,
  }
  Ok(Index(name: virtual.name, columns: config.columns, tokenizer: config.tokenizer, structure: parts.structure, terms: built.terms, term_lookup: built.lookup, docsize: docsize, total_rows: averages.rows, column_totals: averages.column_totals, avgdl: avgdl, contracted: contracted))
}
