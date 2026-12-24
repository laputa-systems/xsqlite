##! Bounded parser for the pinned sqllogictest corpus format.
##! Recognizes statement ok/error, query (types, sort mode, optional label),
##! skipif/onlyif, hash-threshold, halt, and value or hash results. Any other
##! record, malformed header, oversized line or oversized file fails parsing.

## Parse, bound and format failures, with a line number for malformed records.
export error SlqError =
  Malformed(line: Int, message: Str) |
  TooLarge(message: Str) |
  Io(message: Str)

## Largest corpus file accepted by the bounded reader.
export const MAX_FILE_BYTES = 16777216
## Largest single corpus line accepted by the bounded reader.
export const MAX_LINE_BYTES = 1048576

## One skipif or onlyif guard attached to the following record.
export type Condition = {only: Bool, engine: Str}

## Expected query result: literal rendered values or a count and md5 hash.
export type Expected = {kind: Str, values: List[Str], count: Int, hash: Str}

## One parsed sqllogictest record. Unused fields are empty for header records.
export type SlqRecord = {
  kind: Str,
  line: Int,
  conditions: List[Condition],
  expect: Str,
  types: Str,
  sort: Str,
  label: Str,
  sql: Str,
  expected: Expected,
  threshold: Int
}

## All records of one file plus statement and query record counts.
export type Parsed = {records: List[SlqRecord], statements: Int, queries: Int}

type Line = {number: Int, text: Str}
type HashLine = {count: Int, hash: Str}

pure blank_expected() -> Expected {
  Expected(kind: "values", values: [], count: 0, hash: "")
}

pure empty_record(kind: Str, line: Int, conditions: List[Condition]) -> SlqRecord {
  SlqRecord(kind: kind, line: line, conditions: conditions, expect: "", types: "",
            sort: "", label: "", sql: "", expected: blank_expected(), threshold: 0)
}

pure is_lower_hex(c: Str) -> Bool {
  let b = c.byte_at(0) ?? -1
  (b >= 48 and b <= 57) or (b >= 97 and b <= 102)
}

pure is_digits(s: Str) -> Bool {
  if s.byte_len() == 0 { return false }
  for i in range(s.byte_len()) {
    let b = s.byte_at(i) ?? -1
    if b < 48 or b > 57 { return false }
  }
  true
}

pure parse_hash_line(line: Str) -> HashLine? {
  let parts = line.split(separator: " values hashing to ")
  if parts.len() != 2 { return null }
  if !is_digits(parts[0]) { return null }
  if parts[1].byte_len() != 32 { return null }
  for i in range(32) {
    let c = parts[1].byte_slice(i, 1)
    if !is_lower_hex(c) { return null }
  }
  let count = parts[0].parse_int() ?? -1
  if count < 0 { return null }
  HashLine(count: count, hash: parts[1])
}

## Parses one decoded corpus file, failing on any unrecognized construct.
export proc parse_text(text: Str, source: Str) -> Result[Parsed, SlqError] {
  let raw = text.split("\n")
  var lines: List[Line] = []
  for index in range(raw.len()) {
    let number = index + 1
    var line = raw[index]
    if line.byte_len() > MAX_LINE_BYTES {
      return Err(SlqError.TooLarge(message: f"{source}:{number}: line exceeds {MAX_LINE_BYTES} bytes"))
    }
    if line.byte_len() > 0 and line.byte_at(line.byte_len() - 1) == 13 {
      line = line.byte_slice(0, line.byte_len() - 1)
    }
    if line.trim().is_empty() {
      line = ""
    }
    if line.starts_with("#") {
      continue
    }
    lines += [Line(number: number, text: line)]
  }

  var records: List[SlqRecord] = []
  var statements = 0
  var queries = 0
  var i = 0
  while i < lines.len() {
    while i < lines.len() and lines[i].text == "" {
      i += 1
    }
    if i >= lines.len() { break }

    var conditions: List[Condition] = []
    var tokens = lines[i].text.fields()
    while tokens.len() > 0 and (tokens[0] == "skipif" or tokens[0] == "onlyif") {
      if tokens.len() < 2 {
        return Err(SlqError.Malformed(line: lines[i].number, message: "skipif/onlyif needs an engine"))
      }
      if tokens.len() > 2 and !tokens[2].starts_with("#") {
        return Err(SlqError.Malformed(line: lines[i].number, message: "unexpected fields after skipif/onlyif"))
      }
      conditions += [Condition(only: tokens[0] == "onlyif", engine: tokens[1].lower())]
      i += 1
      if i >= lines.len() {
        return Err(SlqError.Malformed(line: lines[i - 1].number, message: "directive has no record"))
      }
      tokens = lines[i].text.fields()
    }
    if tokens.len() == 0 {
      return Err(SlqError.Malformed(line: lines[i].number, message: "empty record header"))
    }

    let header_line = lines[i].number
    let kind = tokens[0]
    i += 1

    if kind == "hash-threshold" {
      if tokens.len() != 2 {
        return Err(SlqError.Malformed(line: header_line, message: "hash-threshold needs one value"))
      }
      let value = tokens[1].parse_int() ?? -1
      if value < 0 {
        return Err(SlqError.Malformed(line: header_line, message: "hash-threshold must be a nonnegative integer"))
      }
      if i < lines.len() and lines[i].text != "" {
        return Err(SlqError.Malformed(line: lines[i].number, message: "unexpected content after hash-threshold"))
      }
      records += [SlqRecord(kind: "hash-threshold", line: header_line, conditions: conditions,
                            expect: "", types: "", sort: "", label: "", sql: "",
                            expected: blank_expected(), threshold: value)]
      continue
    }

    if kind == "halt" {
      if tokens.len() != 1 {
        return Err(SlqError.Malformed(line: header_line, message: "halt takes no arguments"))
      }
      if i < lines.len() and lines[i].text != "" {
        return Err(SlqError.Malformed(line: lines[i].number, message: "unexpected content after halt"))
      }
      records += [empty_record("halt", header_line, conditions)]
      continue
    }

    if kind == "statement" {
      if tokens.len() != 2 {
        return Err(SlqError.Malformed(line: header_line, message: "statement needs exactly ok or error"))
      }
      if tokens[1] != "ok" and tokens[1] != "error" {
        return Err(SlqError.Malformed(line: header_line, message: f"unknown statement expectation: {tokens[1]}"))
      }
      var sql_lines: List[Str] = []
      while i < lines.len() and lines[i].text != "" {
        sql_lines += [lines[i].text]
        i += 1
      }
      if sql_lines.len() == 0 {
        return Err(SlqError.Malformed(line: header_line, message: "statement has no SQL"))
      }
      var record = empty_record("statement", header_line, conditions)
      record.expect = tokens[1]
      record.sql = sql_lines.join("\n")
      records += [record]
      statements += 1
      continue
    }

    if kind == "query" {
      if tokens.len() != 3 and tokens.len() != 4 {
        return Err(SlqError.Malformed(line: header_line, message: "query needs type string, sort mode and optional label"))
      }
      let types = tokens[1]
      if types.byte_len() == 0 {
        return Err(SlqError.Malformed(line: header_line, message: "query has an empty type string"))
      }
      for t in range(types.byte_len()) {
        let c = types.byte_slice(t, 1)
        if c != "I" and c != "T" and c != "R" {
          return Err(SlqError.Malformed(line: header_line, message: f"unknown query type character: {c}"))
        }
      }
      let sort_mode = tokens[2]
      if sort_mode != "nosort" and sort_mode != "rowsort" and sort_mode != "valuesort" {
        return Err(SlqError.Malformed(line: header_line, message: f"unknown sort mode: {sort_mode}"))
      }
      var label = ""
      if tokens.len() == 4 {
        if tokens[3].starts_with("#") {
          return Err(SlqError.Malformed(line: header_line, message: "unexpected comment after query header"))
        }
        label = tokens[3]
      }

      var sql_lines: List[Str] = []
      var found_separator = false
      while i < lines.len() and lines[i].text != "" {
        if lines[i].text == "----" {
          found_separator = true
          i += 1
          break
        }
        sql_lines += [lines[i].text]
        i += 1
      }
      if sql_lines.len() == 0 {
        return Err(SlqError.Malformed(line: header_line, message: "query has no SQL"))
      }
      var expected_lines: List[Str] = []
      if found_separator {
        while i < lines.len() and lines[i].text != "" {
          expected_lines += [lines[i].text]
          i += 1
        }
      }
      var expected = blank_expected()
      if expected_lines.len() == 1 {
        if let h = parse_hash_line(expected_lines[0]) {
          expected = Expected(kind: "hash", values: [], count: h.count, hash: h.hash)
        } else {
          expected = Expected(kind: "values", values: expected_lines, count: expected_lines.len(), hash: "")
        }
      } else if expected_lines.len() > 0 {
        expected = Expected(kind: "values", values: expected_lines, count: expected_lines.len(), hash: "")
      }
      var record = empty_record("query", header_line, conditions)
      record.types = types
      record.sort = sort_mode
      record.label = label
      record.sql = sql_lines.join("\n")
      record.expected = expected
      records += [record]
      queries += 1
      continue
    }

    return Err(SlqError.Malformed(line: header_line, message: f"unknown record type: {kind}"))
  }
  Ok(Parsed(records: records, statements: statements, queries: queries))
}

## Reads a file with a byte bound and parses it as sqllogictest.
export proc parse_file(path: Path) -> Result[Parsed, SlqError] {
  let opened = path.read_prefix(MAX_FILE_BYTES + 1)
  var read_failure = ""
  var data: Bytes = b""
  if let Err(error) = opened {
    read_failure = f"{path.display()}: {error.message}"
  }
  if let Ok(bytes) = opened {
    data = bytes
  }
  if read_failure != "" {
    return Err(SlqError.Io(message: read_failure))
  }
  if data.len() > MAX_FILE_BYTES {
    return Err(SlqError.TooLarge(message: f"{path.display()}: file exceeds {MAX_FILE_BYTES} bytes"))
  }
  let decoded = data.utf8()
  var decode_failure = ""
  var text = ""
  if let Err(error) = decoded {
    decode_failure = f"{path.display()}: invalid UTF-8: {error.message}"
  }
  if let Ok(value) = decoded {
    text = value
  }
  if decode_failure != "" {
    return Err(SlqError.Io(message: decode_failure))
  }
  parse_text(text, path.display())
}

## Applies skipif and onlyif guards for an engine name, case-insensitively.
export pure is_skipped(conditions: List[Condition], engine: Str) -> Bool {
  let wanted = engine.lower()
  for condition in conditions {
    let matches = condition.engine == wanted
    if condition.only and !matches { return true }
    if !condition.only and matches { return true }
  }
  false
}

## Formats a parse failure for diagnostics.
export pure describe_error(error: SlqError) -> Str {
  match error {
    SlqError.Malformed {line, message} => f"line {line}: {message}"
    SlqError.TooLarge {message} => message
    SlqError.Io {message} => message
  }
}
