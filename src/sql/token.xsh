##! SQLite SQL lexer: tokens, byte ranges, quoting and keyword folding.

## A token's lexical category and payload.
export enum TokKind {
  Word,
  Quoted(Quote, Str),
  StringLit(Str),
  BlobLit(Str),
  IntLit(Int),
  RealLit(Float),
  HexBig,
  Param(ParamSpec),
  Op,
  Eof,
  Illegal
}

## Identifier quoting style other than a single-quoted string.
export enum Quote {
  Double,
  Bracket,
  Backtick
}

## Parameter syntax family.
export enum ParamKind {
  Anonymous,
  Numbered,
  Named
}

## A parameter token's spelling and numeric index when numbered.
export type ParamSpec = {kind: ParamKind, number: Int, name: Str}

## A token with its byte range and raw source text.
export type Tok = {kind: TokKind, start: Int, end: Int, text: Str}

const RESERVED: List[Str] = [
  "add", "all", "alter", "and", "as", "autoincrement", "between", "case", "check",
  "collate", "commit", "constraint", "create", "default", "deferrable", "delete",
  "distinct", "drop", "else", "escape", "except", "exists", "foreign", "from",
  "group", "having", "in", "index", "insert", "intersect", "into", "is", "isnull",
  "join", "limit", "not", "nothing", "notnull", "null", "on", "or", "order",
  "primary", "references", "returning", "select", "set", "table", "then", "to",
  "transaction", "union", "unique", "update", "using", "values", "when", "where"
]

pure is_ident_start(b: Int) -> Bool {
  (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 or b >= 128
}

pure is_ident_char(b: Int) -> Bool {
  is_ident_start(b) or (b >= 48 and b <= 57) or b == 36
}

pure is_digit(b: Int) -> Bool {
  b >= 48 and b <= 57
}


pure ascii_fold(text: Str) -> Str {
  let lowered = text.lower()
  if lowered == text { return text }
  var i = 0
  let n = text.byte_len()
  while i < n {
    if (text.byte_at(i) ?? 0) >= 128 { return text }
    i = i + 1
  }
  lowered
}

## Folds ASCII letters of a keyword spelling to lower case.
export pure fold(text: Str) -> Str {
  ascii_fold(text)
}

## Reports whether a folded bare word cannot be used as an identifier.
export pure is_reserved_folded(folded: Str) -> Bool {
  if folded.byte_len() > 13 { return false }
  folded in RESERVED
}

## Reports whether a bare word cannot be used as an identifier.
export pure is_reserved_keyword(word: Str) -> Bool {
  is_reserved_folded(ascii_fold(word))
}

## Reports whether a token is a bare word equal to a keyword.
export pure is_keyword(tok: Tok, word: Str) -> Bool {
  match tok.kind {
    Word => ascii_fold(tok.text) == word,
    else => false
  }
}

pure slice(text: Str, from: Int, to: Int) -> Str {
  text.byte_slice(offset: from, length: to - from)
}

pure illegal(text: Str, from: Int, to: Int) -> Tok {
  Tok(kind: Illegal, start: from, end: to, text: slice(text, from, to))
}

pure op_tok(text: Str, from: Int, to: Int) -> Tok {
  Tok(kind: Op, start: from, end: to, text: slice(text, from, to))
}

pure eof_tok(text: Str) -> Tok {
  let n = text.byte_len()
  Tok(kind: Eof, start: n, end: n, text: "")
}

pure scan_bracket(text: Str, start: Int) -> Tok {
  let n = text.byte_len()
  var i = start + 1
  var closed = false
  while i < n and !closed {
    if (text.byte_at(i) ?? 0) == 93 {
      closed = true
    } else {
      i = i + 1
    }
  }
  if !closed {
    illegal(text, start, n)
  } else {
    let decoded = slice(text, start + 1, i)
    let end = i + 1
    Tok(kind: Quoted(Bracket, decoded), start: start, end: end, text: slice(text, start, end))
  }
}

pure scan_quoted(text: Str, start: Int, quote: Int, marker: Str) -> Tok {
  let n = text.byte_len()
  var i = start + 1
  var seg = start + 1
  var closed = false
  var decoded = ""
  while i < n and !closed {
    let b = text.byte_at(i) ?? 0
    if b == quote {
      decoded = decoded + slice(text, seg, i)
      if (text.byte_at(i + 1) ?? 0) == quote {
        decoded = decoded + marker
        i = i + 2
        seg = i
      } else {
        closed = true
        i = i + 1
      }
    } else {
      i = i + 1
    }
  }
  if !closed {
    illegal(text, start, n)
  } else {
    let kind = if quote == 39 {
      StringLit(decoded)
    } else if quote == 34 {
      Quoted(Double, decoded)
    } else {
      Quoted(Backtick, decoded)
    }
    Tok(kind: kind, start: start, end: i, text: slice(text, start, i))
  }
}

type DigitRun = {pos: Int, count: Int, bad: Bool, us: Bool, value: Int, fits: Bool}

pure is_hex_digit(b: Int) -> Bool {
  (b >= 48 and b <= 57) or (b >= 65 and b <= 70) or (b >= 97 and b <= 102)
}

pure hex_val(b: Int) -> Int {
  if b >= 48 and b <= 57 {
    b - 48
  } else if b >= 65 and b <= 70 {
    b - 55
  } else {
    b - 87
  }
}

pure scan_digit_run(text: Str, from: Int) -> DigitRun {
  let n = text.byte_len()
  var i = from
  var count = 0
  var bad = false
  var us = false
  var prev_digit = false
  var go = true
  var value = 0
  var fits = true
  while i < n and go {
    let b = text.byte_at(i) ?? 0
    if b >= 48 and b <= 57 {
      count = count + 1
      if fits {
        if count <= 15 {
          value = value * 10 + (b - 48)
        } else {
          fits = false
        }
      }
      prev_digit = true
      i = i + 1
    } else if b == 95 {
      us = true
      if !prev_digit {
        bad = true
      }
      let next_b = text.byte_at(i + 1) ?? 0
      if next_b < 48 or next_b > 57 {
        bad = true
      }
      prev_digit = false
      i = i + 1
    } else {
      go = false
    }
  }
  DigitRun(pos: i, count:, bad:, us:, value:, fits:)
}

pure extend_ident(text: Str, from: Int) -> Int {
  let n = text.byte_len()
  var i = from
  while i < n {
    let b = text.byte_at(i) ?? 0
    if (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 or (b >= 48 and b <= 57) or b == 36 or b >= 128 {
      i = i + 1
    } else {
      break
    }
  }
  i
}

pure strip_underscores(text: Str) -> Str {
  var out = ""
  let n = text.byte_len()
  var i = 0
  var seg = 0
  while i < n {
    if (text.byte_at(i) ?? 0) == 95 {
      if i > seg {
        out = out + slice(text, seg, i)
      }
      seg = i + 1
    }
    i = i + 1
  }
  if i > seg {
    out = out + slice(text, seg, i)
  }
  out
}

pure scan_hex(text: Str, start: Int) -> Tok {
  let n = text.byte_len()
  var i = start + 2
  var bad = false
  var count = 0
  var prev_digit = false
  var go = true
  while i < n and go {
    let b = text.byte_at(i) ?? 0
    if is_hex_digit(b) {
      count = count + 1
      prev_digit = true
      i = i + 1
    } else if b == 95 {
      if !prev_digit {
        bad = true
      }
      if !is_hex_digit(text.byte_at(i + 1) ?? 0) {
        bad = true
      }
      prev_digit = false
      i = i + 1
    } else {
      go = false
    }
  }
  if i < n and is_ident_char(text.byte_at(i) ?? 0) {
    bad = true
    i = extend_ident(text, i)
  }
  if bad or count == 0 {
    illegal(text, start, i)
  } else {
    let clean = strip_underscores(slice(text, start + 2, i))
    var z = 0
    let clen = clean.byte_len()
    while z < clen and (clean.byte_at(z) ?? 0) == 48 {
      z = z + 1
    }
    let sig = clean.byte_slice(offset: z, length: clen - z)
    let len = sig.byte_len()
    if len > 16 {
      Tok(kind: HexBig, start: start, end: i, text: slice(text, start, i))
    } else if len == 16 and hex_val(sig.byte_at(0) ?? 0) >= 8 {
      var v = 0
      var j = 0
      while j < len {
        v = v * 16 + (15 - hex_val(sig.byte_at(j) ?? 0))
        j = j + 1
      }
      Tok(kind: IntLit(-v - 1), start: start, end: i, text: slice(text, start, i))
    } else {
      var v = 0
      var j = 0
      while j < len {
        v = v * 16 + hex_val(sig.byte_at(j) ?? 0)
        j = j + 1
      }
      Tok(kind: IntLit(v), start: start, end: i, text: slice(text, start, i))
    }
  }
}

pure scan_decimal(text: Str, start: Int) -> Tok {
  let n = text.byte_len()
  var i = start
  var bad = false
  var has_dot = false
  var has_exp = false
  var has_us = false
  if (text.byte_at(i) ?? 0) == 46 {
    has_dot = true
    i = i + 1
  }
  let first = scan_digit_run(text, i)
  i = first.pos
  if first.bad {
    bad = true
  }
  if first.us { has_us = true }
  if !has_dot and i < n and (text.byte_at(i) ?? 0) == 46 {
    has_dot = true
    i = i + 1
    let frac = scan_digit_run(text, i)
    i = frac.pos
    if frac.bad {
      bad = true
    }
    if frac.us { has_us = true }
  }
  if i < n and ((text.byte_at(i) ?? 0) == 101 or (text.byte_at(i) ?? 0) == 69) {
    has_exp = true
    let e_pos = i
    i = i + 1
    let sign = text.byte_at(i) ?? 0
    if sign == 43 or sign == 45 {
      i = i + 1
    }
    let exp_start = i
    let er = scan_digit_run(text, i)
    i = er.pos
    if er.bad {
      bad = true
    }
    if er.us { has_us = true }
    if er.count == 0 {
      bad = true
      if i == exp_start {
        i = e_pos + 1
      }
    }
  }
  if i < n and is_ident_char(text.byte_at(i) ?? 0) {
    bad = true
    i = extend_ident(text, i)
  }
  if bad {
    illegal(text, start, i)
  } else {
    let raw = slice(text, start, i)
    let clean = if has_us { strip_underscores(raw) } else { raw }
    if !has_dot and !has_exp {
      if !has_us and first.fits and first.count > 0 {
        Tok(kind: IntLit(first.value), start: start, end: i, text: raw)
      } else {
      match clean.parse_int() {
        Ok(v) => Tok(kind: IntLit(v), start: start, end: i, text: raw),
        Err(_) => match clean.parse_float() {
          Ok(f) => Tok(kind: RealLit(f), start: start, end: i, text: raw),
          Err(_) => illegal(text, start, i)
        }
      }
      }
    } else {
      match clean.parse_float() {
        Ok(f) => Tok(kind: RealLit(f), start: start, end: i, text: raw),
        Err(_) => illegal(text, start, i)
      }
    }
  }
}

pure scan_number(text: Str, start: Int) -> Tok {
  let b0 = text.byte_at(start) ?? 0
  let b1 = text.byte_at(start + 1) ?? 0
  if b0 == 48 and (b1 == 120 or b1 == 88) {
    scan_hex(text, start)
  } else {
    scan_decimal(text, start)
  }
}

pure scan_blob(text: Str, start: Int) -> Tok {
  let n = text.byte_len()
  var i = start + 2
  var closed = false
  var valid = true
  while i < n and !closed {
    let b = text.byte_at(i) ?? 0
    if b == 39 {
      closed = true
      i = i + 1
    } else {
      if !is_hex_digit(b) {
        valid = false
      }
      i = i + 1
    }
  }
  if !closed {
    illegal(text, start, n)
  } else {
    let hex = slice(text, start + 2, i - 1)
    if !valid or hex.byte_len() % 2 != 0 {
      illegal(text, start, i)
    } else {
      Tok(kind: BlobLit(hex), start: start, end: i, text: slice(text, start, i))
    }
  }
}

pure scan_dollar(text: Str, start: Int) -> Tok {
  let n = text.byte_len()
  var i = start + 1
  let idstart = i
  while i < n {
    let cb = text.byte_at(i) ?? 0
    if (cb >= 65 and cb <= 90) or (cb >= 97 and cb <= 122) or cb == 95 or (cb >= 48 and cb <= 57) or cb == 36 or cb >= 128 {
      i = i + 1
    } else {
      break
    }
  }
  if i == idstart {
    illegal(text, start, start + 1)
  } else {
    var go = true
    while go {
      if i + 1 < n and (text.byte_at(i) ?? 0) == 58 and (text.byte_at(i + 1) ?? 0) == 58 and is_ident_start(text.byte_at(i + 2) ?? 0) {
        i = i + 2
        while i < n and is_ident_char(text.byte_at(i) ?? 0) {
          i = i + 1
        }
      } else if i < n and (text.byte_at(i) ?? 0) == 40 {
        i = i + 1
        while i < n and (text.byte_at(i) ?? 0) != 41 {
          i = i + 1
        }
        if i < n {
          i = i + 1
        } else {
          go = false
        }
      } else {
        go = false
      }
    }
    let name = slice(text, start, i)
    Tok(kind: Param(ParamSpec(kind: Named, number: 0, name: name)), start: start, end: i, text: name)
  }
}

pure scan_param(text: Str, start: Int) -> Tok {
  let n = text.byte_len()
  let b = text.byte_at(start) ?? 0
  if b == 63 {
    var i = start + 1
    let dstart = i
    while i < n and is_digit(text.byte_at(i) ?? 0) {
      i = i + 1
    }
    if i == dstart {
      Tok(kind: Param(ParamSpec(kind: Anonymous, number: 0, name: "")), start: start, end: i, text: slice(text, start, i))
    } else {
      let digits = slice(text, dstart, i)
      let num = match digits.parse_int() {
        Ok(v) => v,
        Err(_) => -1
      }
      Tok(kind: Param(ParamSpec(kind: Numbered, number: num, name: "")), start: start, end: i, text: slice(text, start, i))
    }
  } else if b == 58 or b == 64 {
    var i = start + 1
    let idstart = i
    while i < n and is_ident_char(text.byte_at(i) ?? 0) {
      i = i + 1
    }
    if i == idstart {
      illegal(text, start, start + 1)
    } else {
      let name = slice(text, start, i)
      Tok(kind: Param(ParamSpec(kind: Named, number: 0, name: name)), start: start, end: i, text: name)
    }
  } else {
    scan_dollar(text, start)
  }
}

pure scan_word(text: Str, start: Int) -> Tok {
  let n = text.byte_len()
  let b0 = text.byte_at(start) ?? 0
  if (b0 == 120 or b0 == 88) and (text.byte_at(start + 1) ?? 0) == 39 {
    scan_blob(text, start)
  } else {
    var i = start + 1
    while i < n {
      let b = text.byte_at(i) ?? 0
      if (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 or (b >= 48 and b <= 57) or b == 36 or b >= 128 {
        i = i + 1
      } else {
        break
      }
    }
    Tok(kind: Word, start: start, end: i, text: slice(text, start, i))
  }
}

pure is_illegal(tok: Tok) -> Bool {
  match tok.kind {
    Illegal => true,
    else => false
  }
}

## Tokenizes SQL text up to the first lexical error.
export pure tokenize(text: Str) -> List[Tok] {
  let n = text.byte_len()
  var out: List[Tok] = []
  var i = 0
  var done = false
  while i < n and !done {
    let b = text.byte_at(i) ?? 0
    if b == 32 or b == 9 or b == 10 or b == 11 or b == 12 or b == 13 {
      i = i + 1
    } else if b == 45 and (text.byte_at(i + 1) ?? 0) == 45 {
      i = i + 2
      while i < n and (text.byte_at(i) ?? 0) != 10 and (text.byte_at(i) ?? 0) != 13 {
        i = i + 1
      }
    } else if b == 47 and (text.byte_at(i + 1) ?? 0) == 42 {
      if i + 2 < n {
        var j = i + 2
        var found = false
        var go = true
        while j + 1 < n and go {
          if (text.byte_at(j) ?? 0) == 42 and (text.byte_at(j + 1) ?? 0) == 47 {
            found = true
            j = j + 2
            go = false
          } else {
            j = j + 1
          }
        }
        if found {
          i = j
        } else {
          i = n
        }
      } else {
        out += [op_tok(text, i, i + 1)]
        i = i + 1
      }
    } else if b == 39 or b == 34 or b == 96 or b == 91 or b == 120 or b == 88 {
      let tok = if b == 39 {
        scan_quoted(text, i, 39, "'")
      } else if b == 34 {
        scan_quoted(text, i, 34, "\"")
      } else if b == 96 {
        scan_quoted(text, i, 96, "`")
      } else if b == 91 {
        scan_bracket(text, i)
      } else {
        scan_word(text, i)
      }
      out += [tok]
      if is_illegal(tok) {
        done = true
      } else {
        i = tok.end
      }
    } else if (b >= 48 and b <= 57) or (b == 46 and (text.byte_at(i + 1) ?? 0) >= 48 and (text.byte_at(i + 1) ?? 0) <= 57) {
      let tok = scan_number(text, i)
      out += [tok]
      if is_illegal(tok) {
        done = true
      } else {
        i = tok.end
      }
    } else if b == 63 or b == 58 or b == 64 or b == 36 {
      let tok = scan_param(text, i)
      out += [tok]
      if is_illegal(tok) {
        done = true
      } else {
        i = tok.end
      }
    } else if (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95 or b >= 128 {
      let tok = scan_word(text, i)
      out += [tok]
      if is_illegal(tok) {
        done = true
      } else {
        i = tok.end
      }
    } else if b == 124 {
      let width = if (text.byte_at(i + 1) ?? 0) == 124 { 2 } else { 1 }
      out += [op_tok(text, i, i + width)]
      i = i + width
    } else if b == 45 {
      let width = if (text.byte_at(i + 1) ?? 0) == 62 {
        if (text.byte_at(i + 2) ?? 0) == 62 { 3 } else { 2 }
      } else {
        1
      }
      out += [op_tok(text, i, i + width)]
      i = i + width
    } else if b == 60 {
      let nb = (text.byte_at(i + 1) ?? 0)
      let width = if nb == 61 or nb == 62 or nb == 60 { 2 } else { 1 }
      out += [op_tok(text, i, i + width)]
      i = i + width
    } else if b == 62 {
      let nb = (text.byte_at(i + 1) ?? 0)
      let width = if nb == 61 or nb == 62 { 2 } else { 1 }
      out += [op_tok(text, i, i + width)]
      i = i + width
    } else if b == 33 {
      if (text.byte_at(i + 1) ?? 0) == 61 {
        out += [op_tok(text, i, i + 2)]
        i = i + 2
      } else {
        out += [illegal(text, i, i + 1)]
        done = true
      }
    } else if b == 61 {
      let width = if (text.byte_at(i + 1) ?? 0) == 61 { 2 } else { 1 }
      out += [op_tok(text, i, i + width)]
      i = i + width
    } else if b == 43 or b == 42 or b == 47 or b == 37 or b == 38 or b == 126 or b == 40 or b == 41 or b == 44 or b == 59 or b == 46 {
      out += [op_tok(text, i, i + 1)]
      i = i + 1
    } else {
      out += [illegal(text, i, i + 1)]
      done = true
    }
  }
  out += [eof_tok(text)]
  out
}
