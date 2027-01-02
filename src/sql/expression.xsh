##! SQLite expression and query parser over the token stream.

use src.contracts.ast
use src.contracts.failure
use src.contracts.transaction
use src.contracts.value
use bytes
use src.sql.token

## A parser cursor over one SQL text's tokens.
export type Ctx = {text: Str, toks: List[token.Tok], limits: transaction.Limits, start: Int}

## A successful parse step and the next token position.
export type Step[T] = {pos: Int, value: T}

## Parsed LIMIT and OFFSET clauses.
export type LimitOffset = {limit: ast.Expr?, offset: ast.Expr?}

type ParamState = {names: List[Str], count: Int}

type ParamStep = {state: ParamState, index: Int}

## Checks SQL length and tokenizes text into a fresh cursor.
export pure make_ctx(text: Str, limits: transaction.Limits) -> Result[Ctx, failure.DbError] {
  if text.byte_len() > limits.sql_bytes {
    Err(failure.DbError.ResourceLimit(limit: "sql_bytes", message: "SQL statement too large"))
  } else {
    Ok(Ctx(text: text, toks: token.tokenize(text), limits: limits, start: 0))
  }
}

## Reads the token at a position, saturating at EOF.
export pure peek(ctx: Ctx, pos: Int) -> token.Tok {
  if pos < ctx.toks.len() {
    ctx.toks[pos]
  } else {
    ctx.toks[ctx.toks.len() - 1]
  }
}

## Reports whether a token is an operator or punctuation with the given text.
export pure is_op(tok: token.Tok, text: Str) -> Bool {
  match tok.kind {
    token.Op => tok.text == text,
    else => false
  }
}

## Reports whether a token is a bare keyword with the given spelling.
export pure is_word(tok: token.Tok, word: Str) -> Bool {
  token.is_keyword(tok, word)
}

## Builds SQLite's syntax error for a token position.
export pure fail_at(tok: token.Tok) -> failure.DbError {
  match tok.kind {
    token.Eof => failure.DbError.Sql(message: "incomplete input"),
    token.Illegal => failure.DbError.Sql(message: "unrecognized token: \"" + tok.text + "\""),
    else => failure.DbError.Sql(message: "near \"" + tok.text + "\": syntax error")
  }
}

## Consumes an expected operator or punctuation.
export pure expect_op(ctx: Ctx, pos: Int, text: Str) -> Result[Int, failure.DbError] {
  let tok = peek(ctx, pos)
  if is_op(tok, text) {
    Ok(pos + 1)
  } else {
    Err(fail_at(tok))
  }
}

## Consumes an expected keyword.
export pure expect_word(ctx: Ctx, pos: Int, word: Str) -> Result[Int, failure.DbError] {
  let tok = peek(ctx, pos)
  if is_word(tok, word) {
    Ok(pos + 1)
  } else {
    Err(fail_at(tok))
  }
}

pure ident_text(tok: token.Tok) -> Str? {
  match tok.kind {
    token.Word => if token.is_reserved_keyword(tok.text) { null } else { tok.text },
    token.Quoted(_, decoded) => decoded,
    token.StringLit(decoded) => decoded,
    else => null
  }
}

pure quoted_double(tok: token.Tok) -> Bool {
  match tok.kind {
    token.Quoted(style, _) => style == token.Double,
    else => false
  }
}

## Parses one identifier, accepting quoted and legacy single-quoted spellings.
export pure parse_ident(ctx: Ctx, pos: Int) -> Result[Step[Str], failure.DbError] {
  let tok = peek(ctx, pos)
  let name = ident_text(tok)
  if name != null {
    Ok(Step(pos: pos + 1, value: name ?? ""))
  } else {
    Err(fail_at(tok))
  }
}

## Parses a schema-qualified table or object name.
export pure parse_table_name(ctx: Ctx, pos: Int) -> Result[Step[ast.TableName], failure.DbError] {
  let first = parse_ident(ctx, pos)?
  if is_op(peek(ctx, first.pos), ".") {
    let second = parse_ident(ctx, first.pos + 1)?
    Ok(Step(pos: second.pos, value: ast.TableName(schema: first.value, name: second.value)))
  } else {
    Ok(Step(pos: first.pos, value: ast.TableName(schema: null, name: first.value)))
  }
}

pure add_param(state: ParamState, spec: token.ParamSpec, limits: transaction.Limits) -> Result[ParamStep, failure.DbError] {
  match spec.kind {
    token.Numbered => {
      if spec.number < 1 or spec.number > 32766 {
        Err(failure.DbError.Sql(message: "variable number must be between ?1 and ?32766"))
      } else if spec.number > limits.parameters {
        Err(failure.DbError.ResourceLimit(limit: "parameters", message: "too many SQL variables"))
      } else {
        var names = state.names
        while names.len() < spec.number {
          names += [""]
        }
        let count = if spec.number > state.count { spec.number } else { state.count }
        Ok(ParamStep(state: ParamState(names: names, count: count), index: spec.number))
      }
    }
    token.Anonymous => {
      let idx = state.count + 1
      if idx > limits.parameters {
        Err(failure.DbError.ResourceLimit(limit: "parameters", message: "too many SQL variables"))
      } else if idx > 32766 {
        Err(failure.DbError.Sql(message: "too many SQL variables"))
      } else {
        Ok(ParamStep(state: ParamState(names: state.names + [""], count: idx), index: idx))
      }
    }
    token.Named => {
      var existing = 0
      var i = 0
      while i < state.names.len() {
        if state.names[i] == spec.name {
          existing = i + 1
        }
        i = i + 1
      }
      if existing > 0 {
        Ok(ParamStep(state: state, index: existing))
      } else {
        let idx = state.count + 1
        if idx > limits.parameters {
          Err(failure.DbError.ResourceLimit(limit: "parameters", message: "too many SQL variables"))
        } else if idx > 32766 {
          Err(failure.DbError.Sql(message: "too many SQL variables"))
        } else {
          Ok(ParamStep(state: ParamState(names: state.names + [spec.name], count: idx), index: idx))
        }
      }
    }
  }
}

## Assigns SQLite binding indexes to parameters in a token range.
export pure param_names(ctx: Ctx, start_tok: Int, end_tok: Int) -> Result[List[Str?], failure.DbError] {
  var state = ParamState(names: [], count: 0)
  var i = start_tok
  var go = true
  while i < end_tok and go {
    match ctx.toks[i].kind {
      token.Param(spec) => {
        let next = add_param(state, spec, ctx.limits)?
        state = ParamState(names: next.state.names, count: next.state.count)
      },
      else => ()
    }
    i = i + 1
  }
  let names = state.names
  var out: List[Str?] = []
  var j = 0
  while j < names.len() {
    let nm = names[j]
    if nm == "" {
      out += [null]
    } else {
      let opt: Str? = nm
      out += [opt]
    }
    j = j + 1
  }
  Ok(out)
}

pure param_index(ctx: Ctx, tok_index: Int) -> Result[Int, failure.DbError] {
  var state = ParamState(names: [], count: 0)
  var i = ctx.start
  var last = 0
  while i <= tok_index {
    match ctx.toks[i].kind {
      token.Param(spec) => {
        let next = add_param(state, spec, ctx.limits)?
        state = ParamState(names: next.state.names, count: next.state.count)
        last = next.index
      },
      else => ()
    }
    i = i + 1
  }
  if last == 0 { Err(fail_at(peek(ctx, tok_index))) } else { Ok(last) }
}

pure string_expr(decoded: Str, limits: transaction.Limits) -> Result[ast.Expr, failure.DbError] {
  if decoded.byte_len() > limits.value_bytes {
    Err(failure.DbError.ResourceLimit(limit: "value_bytes", message: "string or blob too big"))
  } else {
    Ok(ast.Literal(value.SqlText(bytes.from_text(decoded))))
  }
}

pure hex_digit(b: Int) -> Int {
  if b >= 48 and b <= 57 {
    b - 48
  } else if b >= 65 and b <= 70 {
    b - 55
  } else {
    b - 87
  }
}

pure blob_expr(hex: Str, limits: transaction.Limits) -> Result[ast.Expr, failure.DbError] {
  if hex.byte_len() / 2 > limits.value_bytes {
    Err(failure.DbError.ResourceLimit(limit: "value_bytes", message: "string or blob too big"))
  } else {
    var vals: List[Int] = []
    var i = 0
    while i < hex.byte_len() {
      let hi = hex_digit(hex.byte_at(i) ?? 0)
      let lo = hex_digit(hex.byte_at(i + 1) ?? 0)
      vals += [hi * 16 + lo]
      i = i + 2
    }
    Ok(ast.Literal(value.SqlBlob(bytes.from_ints(vals) ?? b"")))
  }
}

type IdentPart = {name: Str, double_quoted: Bool}

pure parse_part(ctx: Ctx, pos: Int) -> Result[Step[IdentPart], failure.DbError] {
  let tok = peek(ctx, pos)
  let name = ident_text(tok)
  if name != null {
    Ok(Step(pos: pos + 1, value: IdentPart(name: name ?? "", double_quoted: quoted_double(tok))))
  } else {
    Err(fail_at(tok))
  }
}

pure parse_column_ref(ctx: Ctx, pos: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let first = parse_part(ctx, pos)?
  if is_op(peek(ctx, first.pos), ".") {
    let second = parse_part(ctx, first.pos + 1)?
    if is_op(peek(ctx, second.pos), ".") {
      let third = parse_part(ctx, second.pos + 1)?
      let reference = ast.ColumnRef(schema: first.value.name, table: second.value.name, name: third.value.name, double_quoted: third.value.double_quoted)
      Ok(Step(pos: third.pos, value: ast.Column(reference)))
    } else {
      let reference = ast.ColumnRef(schema: null, table: first.value.name, name: second.value.name, double_quoted: second.value.double_quoted)
      Ok(Step(pos: second.pos, value: ast.Column(reference)))
    }
  } else {
    let reference = ast.ColumnRef(schema: null, table: null, name: first.value.name, double_quoted: first.value.double_quoted)
    Ok(Step(pos: first.pos, value: ast.Column(reference)))
  }
}

pure parse_function_call(ctx: Ctx, name: Str, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  var p = expect_op(ctx, pos, "(")?
  var distinct = false
  var all_flag = false
  var star = false
  var args: List[ast.Expr] = []
  var order_by: List[ast.OrderTerm] = []
  if is_op(peek(ctx, p), ")") {
    p = p + 1
  } else {
    if is_word(peek(ctx, p), "distinct") {
      distinct = true
      p = p + 1
    } else if is_word(peek(ctx, p), "all") {
      all_flag = true
      p = p + 1
    }
    if is_op(peek(ctx, p), ")") {
      p = p + 1
    } else if is_op(peek(ctx, p), "*") {
      if distinct or all_flag {
        return Err(fail_at(peek(ctx, p)))
      }
      star = true
      p = p + 1
      p = expect_op(ctx, p, ")")?
    } else {
      let first = parse_expr(ctx, p, depth + 1)?
      args += [first.value]
      p = first.pos
      var more = true
      while more and is_op(peek(ctx, p), ",") {
        let item = parse_expr(ctx, p + 1, depth + 1)?
        args += [item.value]
        p = item.pos
      }
      if is_word(peek(ctx, p), "order") {
        let ordered = parse_order_by(ctx, p, depth + 1)?
        order_by = ordered.value
        p = ordered.pos
      }
      p = expect_op(ctx, p, ")")?
    }
  }
  var filter: ast.Expr? = null
  if is_word(peek(ctx, p), "filter") and is_op(peek(ctx, p + 1), "(") {
    let f1 = expect_op(ctx, p + 1, "(")?
    let f2 = expect_word(ctx, f1, "where")?
    let f3 = parse_expr(ctx, f2, depth + 1)?
    let f4 = expect_op(ctx, f3.pos, ")")?
    filter = f3.value
    p = f4
  }
  var over: ast.WindowRef? = null
  if is_word(peek(ctx, p), "over") and (is_op(peek(ctx, p + 1), "(") or ident_text(peek(ctx, p + 1)) != null) {
    let after = p + 1
    if is_op(peek(ctx, after), "(") {
      let spec = parse_window_spec(ctx, after + 1, depth + 1)?
      let close = expect_op(ctx, spec.pos, ")")?
      over = ast.WindowInline(spec.value)
      p = close
    } else {
      let window_name = parse_ident(ctx, after)?
      over = ast.WindowName(window_name.value)
      p = window_name.pos
    }
  }
  let call = ast.FunctionCall(name: name, distinct: distinct, star: star, args: args, order_by: order_by, filter: filter, over: over)
  Ok(Step(pos: p, value: ast.Function(call)))
}

pure parse_case(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  var p = pos + 1
  var subject: ast.Expr? = null
  if !is_word(peek(ctx, p), "when") {
    let subj = parse_expr(ctx, p, depth + 1)?
    subject = subj.value
    p = subj.pos
  }
  var arms: List[ast.CaseArm] = []
  while is_word(peek(ctx, p), "when") {
    let condition = parse_expr(ctx, p + 1, depth + 1)?
    let after_then = expect_word(ctx, condition.pos, "then")?
    let result = parse_expr(ctx, after_then, depth + 1)?
    arms += [ast.CaseArm(condition: condition.value, result: result.value)]
    p = result.pos
  }
  if arms.len() == 0 {
    return Err(fail_at(peek(ctx, p)))
  }
  var otherwise: ast.Expr? = null
  if is_word(peek(ctx, p), "else") {
    let alt = parse_expr(ctx, p + 1, depth + 1)?
    otherwise = alt.value
    p = alt.pos
  }
  p = expect_word(ctx, p, "end")?
  let node = ast.CaseExpr(subject: subject, arms: arms, otherwise: otherwise)
  Ok(Step(pos: p, value: ast.Case(node)))
}

pure parse_cast(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let after_open = expect_op(ctx, pos + 1, "(")?
  let inner = parse_expr(ctx, after_open, depth + 1)?
  let after_as = expect_word(ctx, inner.pos, "as")?
  var p = after_as
  var first_start = -1
  var last_end = -1
  var go = true
  while go {
    let tok = peek(ctx, p)
    if ident_text(tok) != null {
      if first_start < 0 {
        first_start = tok.start
      }
      last_end = tok.end
      p = p + 1
    } else {
      go = false
    }
  }
  if first_start >= 0 and is_op(peek(ctx, p), "(") {
    let opened = expect_op(ctx, p, "(")?
    var q = opened
    var count = 0
    var more = true
    while more {
      let sign = peek(ctx, q)
      if is_op(sign, "+") or is_op(sign, "-") {
        q = q + 1
      }
      let number = peek(ctx, q)
      match number.kind {
        token.IntLit(_) => q = q + 1,
        token.RealLit(_) => q = q + 1,
        else => return Err(fail_at(number))
      }
      count = count + 1
      last_end = peek(ctx, q - 1).end
      if is_op(peek(ctx, q), ",") {
        if count >= 2 {
          return Err(fail_at(peek(ctx, q)))
        }
        q = q + 1
      } else {
        more = false
      }
    }
    let closed = expect_op(ctx, q, ")")?
    last_end = peek(ctx, closed - 1).end
    p = closed
  }
  let type_text = if first_start < 0 { "" } else { ctx.text.byte_slice(offset: first_start, length: last_end - first_start) }
  let close = expect_op(ctx, p, ")")?
  Ok(Step(pos: close, value: ast.Cast(inner.value, type_text)))
}

pure parse_raise(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let open = expect_op(ctx, pos + 1, "(")?
  let action_tok = peek(ctx, open)
  if action_tok.kind != token.Word {
    return Err(fail_at(action_tok))
  }
  if is_word(action_tok, "ignore") {
    let close = expect_op(ctx, open + 1, ")")?
    Ok(Step(pos: close, value: ast.Raise(ast.RaiseIgnore, null)))
  } else {
    let action = if is_word(action_tok, "rollback") {
      ast.RaiseRollback
    } else if is_word(action_tok, "abort") {
      ast.RaiseAbort
    } else if is_word(action_tok, "fail") {
      ast.RaiseFail
    } else {
      return Err(fail_at(action_tok))
    }
    let comma = expect_op(ctx, open + 1, ",")?
    let message = parse_expr(ctx, comma, depth + 1)?
    let close = expect_op(ctx, message.pos, ")")?
    let msg_opt: ast.Expr? = message.value
    Ok(Step(pos: close, value: ast.Raise(action, msg_opt)))
  }
}

pure parse_exists(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let open = expect_op(ctx, pos + 1, "(")?
  let query = parse_select(ctx, open, depth + 1, null)?
  let close = expect_op(ctx, query.pos, ")")?
  Ok(Step(pos: close, value: ast.Exists(query.value)))
}

pure parse_paren(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let inside = pos + 1
  if is_word(peek(ctx, inside), "select") or is_word(peek(ctx, inside), "with") or is_word(peek(ctx, inside), "values") {
    let query = parse_select(ctx, inside, depth + 1, null)?
    let close = expect_op(ctx, query.pos, ")")?
    Ok(Step(pos: close, value: ast.Scalar(query.value)))
  } else {
    let first = parse_expr(ctx, inside, depth + 1)?
    if is_op(peek(ctx, first.pos), ",") {
      var items: List[ast.Expr] = [first.value]
      var p = first.pos
      var more = true
      while more and is_op(peek(ctx, p), ",") {
        let item = parse_expr(ctx, p + 1, depth + 1)?
        items += [item.value]
        p = item.pos
      }
      let close = expect_op(ctx, p, ")")?
      Ok(Step(pos: close, value: ast.RowValue(items)))
    } else {
      let close = expect_op(ctx, first.pos, ")")?
      Ok(Step(pos: close, value: first.value))
    }
  }
}

pure parse_word_primary(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let tok = peek(ctx, pos)
  let word = token.fold(tok.text)
  if word == "null" {
    Ok(Step(pos: pos + 1, value: ast.Literal(value.SqlNull)))
  } else if (word == "true" or word == "false") and !is_op(peek(ctx, pos + 1), ".") and !is_op(peek(ctx, pos + 1), "(") {
    Ok(Step(pos: pos + 1, value: ast.Boolean(word == "true")))
  } else if word == "case" {
    parse_case(ctx, pos, depth)
  } else if word == "cast" {
    if is_op(peek(ctx, pos + 1), "(") {
      parse_cast(ctx, pos, depth)
    } else {
      Err(fail_at(tok))
    }
  } else if word == "exists" and is_op(peek(ctx, pos + 1), "(") {
    parse_exists(ctx, pos, depth)
  } else if word == "raise" {
    if is_op(peek(ctx, pos + 1), "(") {
      parse_raise(ctx, pos, depth)
    } else {
      Err(fail_at(tok))
    }
  } else if word == "current_date" or word == "current_time" or word == "current_timestamp" {
    let call = ast.FunctionCall(name: tok.text, distinct: false, star: false, args: [], order_by: [], filter: null, over: null)
    Ok(Step(pos: pos + 1, value: ast.Function(call)))
  } else if token.is_reserved_folded(word) {
    Err(fail_at(tok))
  } else if is_op(peek(ctx, pos + 1), "(") {
    parse_function_call(ctx, tok.text, pos + 1, depth)
  } else if !is_op(peek(ctx, pos + 1), ".") {
    let reference = ast.ColumnRef(schema: null, table: null, name: tok.text, double_quoted: false)
    Ok(Step(pos: pos + 1, value: ast.Column(reference)))
  } else {
    parse_column_ref(ctx, pos)
  }
}

pure parse_quoted_primary(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let tok = peek(ctx, pos)
  match tok.kind {
    token.Quoted(style, decoded) => {
      if is_op(peek(ctx, pos + 1), "(") {
        parse_function_call(ctx, decoded, pos + 1, depth)
      } else {
        parse_column_ref(ctx, pos)
      }
    },
    else => Err(fail_at(tok))
  }
}

pure parse_primary(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  if depth > ctx.limits.expression_depth {
    return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "expression tree is too large"))
  }
  let tok = peek(ctx, pos)
  match tok.kind {
    token.IntLit(v) => Ok(Step(pos: pos + 1, value: ast.Literal(value.SqlInt(v)))),
    token.RealLit(f) => Ok(Step(pos: pos + 1, value: ast.Literal(value.SqlReal(f)))),
    token.HexBig => Err(failure.DbError.Sql(message: "hex literal too big: " + tok.text)),
    token.Illegal => Err(fail_at(tok)),
    token.Eof => Err(fail_at(tok)),
    token.StringLit(decoded) => if is_op(peek(ctx, pos + 1), ".") {
      parse_column_ref(ctx, pos)
    } else {
      match string_expr(decoded, ctx.limits) {
        Ok(expr) => Ok(Step(pos: pos + 1, value: expr)),
        Err(e) => Err(e)
      }
    },
    token.BlobLit(hex) => match blob_expr(hex, ctx.limits) {
      Ok(expr) => Ok(Step(pos: pos + 1, value: expr)),
      Err(e) => Err(e)
    },
    token.Param(spec) => {
      let idx = param_index(ctx, pos)?
      Ok(Step(pos: pos + 1, value: ast.Parameter(idx)))
    },
    token.Op => if tok.text == "(" {
      parse_paren(ctx, pos, depth)
    } else {
      Err(fail_at(tok))
    },
    token.Word => parse_word_primary(ctx, pos, depth),
    token.Quoted(style, decoded) => parse_quoted_primary(ctx, pos, depth)
  }
}

const PREC_OR = 1
const PREC_AND = 2
const PREC_NOT = 3
const PREC_CMP = 4
const PREC_REL = 5
const PREC_BIT = 6
const PREC_ADD = 7
const PREC_MUL = 8
const PREC_CONCAT = 9
const PREC_COLLATE = 10
const PREC_UNARY = 11

pure clean_number_text(raw: Str) -> Str {
  var out = ""
  var i = 0
  let n = raw.byte_len()
  while i < n {
    let b = raw.byte_at(i) ?? 0
    if b != 95 {
      out = out + raw.byte_slice(offset: i, length: 1)
    }
    i = i + 1
  }
  out
}

pure decimal_min_candidate(tok: token.Tok) -> Bool {
  match tok.kind {
    token.RealLit(_) => {
      var clean = clean_number_text(tok.text)
      var i = 0
      while i < clean.byte_len() and (clean.byte_at(i) ?? 0) == 48 {
        i = i + 1
      }
      let sig = clean.byte_slice(offset: i, length: clean.byte_len() - i)
      sig == "9223372036854775808"
    },
    else => false
  }
}

pure tvf_follow_ok(tok: token.Tok) -> Bool {
  match tok.kind {
    token.Eof => true,
    token.Op => tok.text == ";" or tok.text == "," or tok.text == ")" or tok.text == "+" or tok.text == "-" or tok.text == "*" or tok.text == "/" or tok.text == "%" or tok.text == "||" or tok.text == "&" or tok.text == "|" or tok.text == "<<" or tok.text == ">>" or tok.text == "<" or tok.text == "<=" or tok.text == ">" or tok.text == ">=" or tok.text == "=" or tok.text == "==" or tok.text == "!=" or tok.text == "<>" or tok.text == "->" or tok.text == "->>",
    token.Word => ident_text(tok) != null or token.fold(tok.text) in ["and", "or", "is", "in", "like", "glob", "match", "regexp", "between", "not", "collate", "isnull", "notnull", "escape", "from", "where", "group", "having", "window", "order", "limit", "offset", "union", "intersect", "except", "as", "returning", "on", "using", "join", "left", "right", "full", "inner", "cross", "outer", "natural", "indexed", "set", "values", "then", "when", "else", "end"],
    else => false
  }
}

pure parse_in_source(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.InSource], failure.DbError] {
  if is_op(peek(ctx, pos), "(") {
    let inside = pos + 1
    if is_word(peek(ctx, inside), "select") or is_word(peek(ctx, inside), "with") or is_word(peek(ctx, inside), "values") {
      let query = parse_select(ctx, inside, depth + 1, null)?
      let close = expect_op(ctx, query.pos, ")")?
      Ok(Step(pos: close, value: ast.InSelect(query.value)))
    } else if is_op(peek(ctx, inside), ")") {
      Ok(Step(pos: inside + 1, value: ast.InList([])))
    } else {
      let first = parse_expr(ctx, inside, depth + 1)?
      var items: List[ast.Expr] = [first.value]
      var p = first.pos
      var more = true
      while more and is_op(peek(ctx, p), ",") {
        let item = parse_expr(ctx, p + 1, depth + 1)?
        items += [item.value]
        p = item.pos
      }
      let close = expect_op(ctx, p, ")")?
      Ok(Step(pos: close, value: ast.InList(items)))
    }
  } else {
    let name = parse_table_name(ctx, pos)?
    if is_op(peek(ctx, name.pos), "(") {
      var q = expect_op(ctx, name.pos, "(")?
      if !is_op(peek(ctx, q), ")") {
        let first = parse_expr(ctx, q, depth + 1)?
        q = first.pos
        var more = true
        while more and is_op(peek(ctx, q), ",") {
          let item = parse_expr(ctx, q + 1, depth + 1)?
          q = item.pos
        }
      }
      q = expect_op(ctx, q, ")")?
      let after = peek(ctx, q)
      if !tvf_follow_ok(after) {
        return Err(fail_at(after))
      }
      Err(failure.DbError.Unsupported(feature: "table-valued function in IN", message: "a table-valued function IN source cannot be represented"))
    } else {
      Ok(Step(pos: name.pos, value: ast.InTable(name.value)))
    }
  }
}

pure parse_pattern(ctx: Ctx, subject: ast.Expr, negated: Bool, op: ast.PatternOp, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let pattern = parse_expr_prec(ctx, pos, depth + 1, PREC_CMP + 1)?
  var p = pattern.pos
  var escape: ast.Expr? = null
  if op == ast.Like and is_word(peek(ctx, p), "escape") {
    let esc = parse_expr_prec(ctx, p + 1, depth + 1, PREC_CMP + 1)?
    escape = esc.value
    p = esc.pos
  }
  let test = ast.PatternTest(op: op, negated: negated, subject: subject, pattern: pattern.value, escape: escape)
  Ok(Step(pos: p, value: ast.Pattern(test)))
}

pure parse_unary(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let tok = peek(ctx, pos)
  match tok.kind {
    token.Op => {
    let text = tok.text
    if text == "-" {
    let next = peek(ctx, pos + 1)
    let min_int_value = -9223372036854775807 - 1
    let hex_min = match next.kind {
      token.IntLit(v) => v == min_int_value and next.text.byte_len() > 2 and (next.text.byte_at(0) ?? 0) == 48 and ((next.text.byte_at(1) ?? 0) == 120 or (next.text.byte_at(1) ?? 0) == 88),
      else => false
    }
    if hex_min {
      Err(failure.DbError.Sql(message: "hex literal too big: -" + next.text))
    } else if decimal_min_candidate(next) {
      Ok(Step(pos: pos + 2, value: ast.Literal(value.SqlInt(min_int_value))))
    } else {
      let operand = parse_expr_prec(ctx, pos + 1, depth + 1, PREC_UNARY)?
      Ok(Step(pos: operand.pos, value: ast.Unary(ast.Negate, operand.value)))
    }
    } else if text == "+" {
      let operand = parse_expr_prec(ctx, pos + 1, depth + 1, PREC_UNARY)?
      Ok(Step(pos: operand.pos, value: ast.Unary(ast.Identity, operand.value)))
    } else if text == "~" {
      let operand = parse_expr_prec(ctx, pos + 1, depth + 1, PREC_UNARY)?
      Ok(Step(pos: operand.pos, value: ast.Unary(ast.BitNot, operand.value)))
    } else {
      parse_primary(ctx, pos, depth)
    }
    },
    token.Word => if token.is_keyword(tok, "not") {
      let operand = parse_expr_prec(ctx, pos + 1, depth + 1, PREC_NOT)?
      Ok(Step(pos: operand.pos, value: ast.Unary(ast.LogicalNot, operand.value)))
    } else {
      parse_primary(ctx, pos, depth)
    },
    else => parse_primary(ctx, pos, depth),
  }
}

## Parses one SQL expression starting at a token position.
export pure parse_expr(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  parse_expr_prec(ctx, pos, depth, 1)
}

## Parses an unary term expression, stopping before binary operators.
export pure parse_default_expr(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  parse_expr_prec(ctx, pos, depth, PREC_UNARY)
}

pure parse_expr_prec(ctx: Ctx, pos: Int, depth: Int, min_prec: Int) -> Result[Step[ast.Expr], failure.DbError] {
  if depth > ctx.limits.expression_depth {
    return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "expression tree is too large"))
  }
  let first = parse_unary(ctx, pos, depth)?
  var value = first.value
  var p = first.pos
  var go = true
  while go {
    let step = parse_infix_step(ctx, value, p, depth, min_prec)?
    if step.handled {
      value = step.value
      p = step.pos
    } else {
      go = false
    }
  }
  Ok(Step(pos: p, value: value))
}

type InfixStep = {handled: Bool, pos: Int, value: ast.Expr}

pure parse_between(ctx: Ctx, left: ast.Expr, negated: Bool, pos: Int, depth: Int) -> Result[Step[ast.Expr], failure.DbError] {
  let low = parse_expr_prec(ctx, pos, depth + 1, PREC_CMP + 1)?
  let after_and = expect_word(ctx, low.pos, "and")?
  let high = parse_expr_prec(ctx, after_and, depth + 1, PREC_CMP + 1)?
  let range = ast.RangeTest(negated: negated, subject: left, low: low.value, high: high.value)
  Ok(Step(pos: high.pos, value: ast.Between(range)))
}

pure parse_infix_step(ctx: Ctx, left: ast.Expr, pos: Int, depth: Int, min_prec: Int) -> Result[InfixStep, failure.DbError] {
  let tok = peek(ctx, pos)
  let none = InfixStep(handled: false, pos: pos, value: left)
  match tok.kind {
    token.Op => {
      let text = tok.text
      var prec = 0
      var kind = ast.Equal
      if text == "||" {
        prec = PREC_CONCAT
        kind = ast.Concat
      } else if text == "->" {
        prec = PREC_CONCAT
        kind = ast.JsonExtract
      } else if text == "->>" {
        prec = PREC_CONCAT
        kind = ast.JsonExtractText
      } else if text == "*" {
        prec = PREC_MUL
        kind = ast.Multiply
      } else if text == "/" {
        prec = PREC_MUL
        kind = ast.Divide
      } else if text == "%" {
        prec = PREC_MUL
        kind = ast.Remainder
      } else if text == "+" {
        prec = PREC_ADD
        kind = ast.Add
      } else if text == "-" {
        prec = PREC_ADD
        kind = ast.Subtract
      } else if text == "&" {
        prec = PREC_BIT
        kind = ast.BitAnd
      } else if text == "|" {
        prec = PREC_BIT
        kind = ast.BitOr
      } else if text == "<<" {
        prec = PREC_BIT
        kind = ast.ShiftLeft
      } else if text == ">>" {
        prec = PREC_BIT
        kind = ast.ShiftRight
      } else if text == "<" {
        prec = PREC_REL
        kind = ast.Less
      } else if text == "<=" {
        prec = PREC_REL
        kind = ast.LessEqual
      } else if text == ">" {
        prec = PREC_REL
        kind = ast.Greater
      } else if text == ">=" {
        prec = PREC_REL
        kind = ast.GreaterEqual
      } else if text == "=" or text == "==" {
        prec = PREC_CMP
        kind = ast.Equal
      } else if text == "!=" or text == "<>" {
        prec = PREC_CMP
        kind = ast.NotEqual
      }
      if prec == 0 or prec < min_prec {
        Ok(none)
      } else {
        let rhs = parse_expr_prec(ctx, pos + 1, depth + 1, prec + 1)?
        Ok(InfixStep(handled: true, pos: rhs.pos, value: ast.Binary(kind, left, rhs.value)))
      }
    },
    token.Word => {
      let word = token.fold(tok.text)
      if word == "collate" {
        if PREC_COLLATE < min_prec {
          Ok(none)
        } else {
          let name = parse_ident(ctx, pos + 1)?
          Ok(InfixStep(handled: true, pos: name.pos, value: ast.Collate(left, name.value)))
        }
      } else if word == "isnull" {
        if PREC_CMP < min_prec {
          Ok(none)
        } else {
          Ok(InfixStep(handled: true, pos: pos + 1, value: ast.Unary(ast.IsNullTest, left)))
        }
      } else if word == "notnull" {
        if PREC_CMP < min_prec {
          Ok(none)
        } else {
          Ok(InfixStep(handled: true, pos: pos + 1, value: ast.Unary(ast.NotNullTest, left)))
        }
      } else if word == "or" {
        if PREC_OR < min_prec {
          Ok(none)
        } else {
          let rhs = parse_expr_prec(ctx, pos + 1, depth + 1, PREC_OR + 1)?
          Ok(InfixStep(handled: true, pos: rhs.pos, value: ast.Binary(ast.LogicalOr, left, rhs.value)))
        }
      } else if word == "and" {
        if PREC_AND < min_prec {
          Ok(none)
        } else {
          let rhs = parse_expr_prec(ctx, pos + 1, depth + 1, PREC_AND + 1)?
          Ok(InfixStep(handled: true, pos: rhs.pos, value: ast.Binary(ast.LogicalAnd, left, rhs.value)))
        }
      } else if word == "is" {
        if PREC_CMP < min_prec {
          Ok(none)
        } else {
          let after = pos + 1
          if is_word(peek(ctx, after), "not") {
            if is_word(peek(ctx, after + 1), "distinct") and is_word(peek(ctx, after + 2), "from") {
              let rhs = parse_expr_prec(ctx, after + 3, depth + 1, PREC_CMP + 1)?
              Ok(InfixStep(handled: true, pos: rhs.pos, value: ast.Binary(ast.Is, left, rhs.value)))
            } else {
              let rhs = parse_expr_prec(ctx, after + 1, depth + 1, PREC_CMP + 1)?
              Ok(InfixStep(handled: true, pos: rhs.pos, value: ast.Binary(ast.IsNot, left, rhs.value)))
            }
          } else if is_word(peek(ctx, after), "distinct") and is_word(peek(ctx, after + 1), "from") {
            let rhs = parse_expr_prec(ctx, after + 2, depth + 1, PREC_CMP + 1)?
            Ok(InfixStep(handled: true, pos: rhs.pos, value: ast.Binary(ast.IsNot, left, rhs.value)))
          } else {
            let rhs = parse_expr_prec(ctx, after, depth + 1, PREC_CMP + 1)?
            Ok(InfixStep(handled: true, pos: rhs.pos, value: ast.Binary(ast.Is, left, rhs.value)))
          }
        }
      } else if word == "in" {
        if PREC_CMP < min_prec {
          Ok(none)
        } else {
          let source = parse_in_source(ctx, pos + 1, depth)?
          let node = ast.InTest(negated: false, subject: left, source: source.value)
          Ok(InfixStep(handled: true, pos: source.pos, value: ast.In(node)))
        }
      } else if word == "like" or word == "glob" or word == "match" or word == "regexp" {
        if PREC_CMP < min_prec {
          Ok(none)
        } else {
          let op = if word == "like" {
            ast.Like
          } else if word == "glob" {
            ast.Glob
          } else if word == "match" {
            ast.Match
          } else {
            ast.Regexp
          }
          let pat = parse_pattern(ctx, left, false, op, pos + 1, depth)?
          Ok(InfixStep(handled: true, pos: pat.pos, value: pat.value))
        }
      } else if word == "between" {
        if PREC_CMP < min_prec {
          Ok(none)
        } else {
          let range = parse_between(ctx, left, false, pos + 1, depth)?
          Ok(InfixStep(handled: true, pos: range.pos, value: range.value))
        }
      } else if word == "not" {
        let next = peek(ctx, pos + 1)
        if is_word(next, "null") {
          if PREC_CMP < min_prec {
            Ok(none)
          } else {
            Ok(InfixStep(handled: true, pos: pos + 2, value: ast.Unary(ast.NotNullTest, left)))
          }
        } else if PREC_CMP < min_prec {
          Ok(none)
        } else if is_word(next, "in") {
          let source = parse_in_source(ctx, pos + 2, depth)?
          let node = ast.InTest(negated: true, subject: left, source: source.value)
          Ok(InfixStep(handled: true, pos: source.pos, value: ast.In(node)))
        } else if is_word(next, "like") or is_word(next, "glob") or is_word(next, "match") or is_word(next, "regexp") {
          let op = if is_word(next, "like") {
            ast.Like
          } else if is_word(next, "glob") {
            ast.Glob
          } else if is_word(next, "match") {
            ast.Match
          } else {
            ast.Regexp
          }
          let pat = parse_pattern(ctx, left, true, op, pos + 2, depth)?
          Ok(InfixStep(handled: true, pos: pat.pos, value: pat.value))
        } else if is_word(next, "between") {
          let range = parse_between(ctx, left, true, pos + 2, depth)?
          Ok(InfixStep(handled: true, pos: range.pos, value: range.value))
        } else {
          Ok(none)
        }
      } else {
        Ok(none)
      }
    },
    else => Ok(none)
  }
}

pure parse_frame_bound(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.FrameBound], failure.DbError] {
  let tok = peek(ctx, pos)
  if is_word(tok, "unbounded") {
    let next = peek(ctx, pos + 1)
    if is_word(next, "preceding") {
      Ok(Step(pos: pos + 2, value: ast.UnboundedPreceding))
    } else if is_word(next, "following") {
      Ok(Step(pos: pos + 2, value: ast.UnboundedFollowing))
    } else {
      Err(fail_at(next))
    }
  } else if is_word(tok, "current") {
    let after = expect_word(ctx, pos + 1, "row")?
    Ok(Step(pos: after, value: ast.CurrentRow))
  } else {
    let expr = parse_expr_prec(ctx, pos, depth, PREC_NOT)?
    let direction = peek(ctx, expr.pos)
    if is_word(direction, "preceding") {
      Ok(Step(pos: expr.pos + 1, value: ast.Preceding(expr.value)))
    } else if is_word(direction, "following") {
      Ok(Step(pos: expr.pos + 1, value: ast.Following(expr.value)))
    } else {
      Err(fail_at(direction))
    }
  }
}

pure parse_frame(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Frame], failure.DbError] {
  let unit_tok = peek(ctx, pos)
  let unit = if is_word(unit_tok, "rows") {
    ast.Rows
  } else if is_word(unit_tok, "range") {
    ast.Range
  } else if is_word(unit_tok, "groups") {
    ast.Groups
  } else {
    return Err(fail_at(unit_tok))
  }
  var p = pos + 1
  var start: ast.FrameBound = ast.CurrentRow
  var end: ast.FrameBound = ast.CurrentRow
  if is_word(peek(ctx, p), "between") {
    let lower = parse_frame_bound(ctx, p + 1, depth + 1)?
    let before_upper = expect_word(ctx, lower.pos, "and")?
    let upper = parse_frame_bound(ctx, before_upper, depth + 1)?
    start = lower.value
    end = upper.value
    p = upper.pos
  } else {
    let single = parse_frame_bound(ctx, p, depth + 1)?
    start = single.value
    p = single.pos
  }
  var exclude: ast.FrameExclude = ast.ExcludeNoOthers
  if is_word(peek(ctx, p), "exclude") {
    let choice = peek(ctx, p + 1)
    if is_word(choice, "no") {
      p = expect_word(ctx, p + 2, "others")?
      exclude = ast.ExcludeNoOthers
    } else if is_word(choice, "current") {
      p = expect_word(ctx, p + 2, "row")?
      exclude = ast.ExcludeCurrentRow
    } else if is_word(choice, "group") {
      exclude = ast.ExcludeGroup
      p = p + 2
    } else if is_word(choice, "ties") {
      exclude = ast.ExcludeTies
      p = p + 2
    } else {
      return Err(fail_at(choice))
    }
  }
  let frame = ast.Frame(unit: unit, start: start, end: end, exclude: exclude)
  Ok(Step(pos: p, value: frame))
}

pure parse_window_spec(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.WindowSpec], failure.DbError] {
  var p = pos
  var base: Str? = null
  let first_tok = peek(ctx, p)
  if ident_text(first_tok) != null and !is_word(first_tok, "partition") and !is_word(first_tok, "order") and !is_word(first_tok, "range") and !is_word(first_tok, "rows") and !is_word(first_tok, "groups") {
    let base_name = parse_ident(ctx, p)?
    base = base_name.value
    p = base_name.pos
  }
  var partition_by: List[ast.Expr] = []
  var order_by: List[ast.OrderTerm] = []
  var frame: ast.Frame? = null
  if is_word(peek(ctx, p), "partition") {
    let after_by = expect_word(ctx, p + 1, "by")?
    let first = parse_expr(ctx, after_by, depth + 1)?
    partition_by += [first.value]
    p = first.pos
    var more = true
    while more and is_op(peek(ctx, p), ",") {
      let item = parse_expr(ctx, p + 1, depth + 1)?
      partition_by += [item.value]
      p = item.pos
    }
  }
  if is_word(peek(ctx, p), "order") {
    let ordered = parse_order_by(ctx, p, depth + 1)?
    order_by = ordered.value
    p = ordered.pos
  }
  if is_word(peek(ctx, p), "rows") or is_word(peek(ctx, p), "range") or is_word(peek(ctx, p), "groups") {
    let framed = parse_frame(ctx, p, depth + 1)?
    frame = framed.value
    p = framed.pos
  }
  let spec = ast.WindowSpec(base: base, partition_by: partition_by, order_by: order_by, frame: frame)
  Ok(Step(pos: p, value: spec))
}

pure parse_ordering_term(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.OrderTerm], failure.DbError] {
  let expr = parse_expr(ctx, pos, depth)?
  var p = expr.pos
  var descending = false
  var nulls_first: Bool? = null
  if is_word(peek(ctx, p), "asc") {
    p = p + 1
  } else if is_word(peek(ctx, p), "desc") {
    descending = true
    p = p + 1
  }
  if is_word(peek(ctx, p), "nulls") {
    let dir = peek(ctx, p + 1)
    if is_word(dir, "first") {
      nulls_first = true
      p = p + 2
    } else if is_word(dir, "last") {
      nulls_first = false
      p = p + 2
    } else {
      return Err(fail_at(dir))
    }
  }
  let term = ast.OrderTerm(expr: expr.value, descending: descending, nulls_first: nulls_first)
  Ok(Step(pos: p, value: term))
}

pure parse_table_hint(ctx: Ctx, pos: Int) -> Result[Step[ast.IndexHint], failure.DbError] {
  if is_word(peek(ctx, pos), "indexed") {
    let after_by = expect_word(ctx, pos + 1, "by")?
    let name = parse_ident(ctx, after_by)?
    Ok(Step(pos: name.pos, value: ast.IndexedBy(name.value)))
  } else if is_word(peek(ctx, pos), "not") {
    let after = expect_word(ctx, pos + 1, "indexed")?
    Ok(Step(pos: after, value: ast.NotIndexed))
  } else {
    Ok(Step(pos: pos, value: ast.AnyIndex))
  }
}

pure parse_as_alias(ctx: Ctx, pos: Int) -> Result[AliasStep, failure.DbError] {
  if is_word(peek(ctx, pos), "as") {
    let name = parse_ident(ctx, pos + 1)?
    let opt: Str? = name.value
    Ok(AliasStep(alias: opt, pos: name.pos))
  } else {
    Ok(AliasStep(alias: null, pos: pos))
  }
}

## Parses one table reference with its AS alias and index hint.
export pure parse_table_source(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.TableSource], failure.DbError] {
  let table = parse_table_name(ctx, pos)?
  let alias = parse_as_alias(ctx, table.pos)?
  let hint = parse_table_hint(ctx, alias.pos)?
  Ok(Step(pos: hint.pos, value: ast.TableSource(table: table.value, alias: alias.alias, hint: hint.value)))
}

pure attach_alias(src: ast.Source, alias: AliasStep) -> Result[ast.Source, failure.DbError] {
  if alias.alias == null {
    Ok(src)
  } else {
    match src {
      ast.FromTable(t) => Ok(ast.FromTable(ast.TableSource(table: t.table, alias: alias.alias, hint: t.hint))),
      ast.FromSelect(s) => Ok(ast.FromSelect(ast.SelectSource(select: s.select, alias: alias.alias))),
      ast.FromFunction(f) => Ok(ast.FromFunction(ast.FunctionSource(name: f.name, args: f.args, alias: alias.alias))),
      ast.FromJoin(j) => Ok(ast.FromJoin(ast.JoinSource(kind: j.kind, natural: j.natural, left: j.left, right: j.right, on: j.on, using_columns: j.using_columns, alias: alias.alias)))
    }
  }
}

pure parse_source_primary(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Source], failure.DbError] {
  if is_op(peek(ctx, pos), "(") {
    let inside = pos + 1
    if is_word(peek(ctx, inside), "select") or is_word(peek(ctx, inside), "with") or is_word(peek(ctx, inside), "values") {
      let query = parse_select(ctx, inside, depth + 1, null)?
      let close = expect_op(ctx, query.pos, ")")?
      let alias = parse_optional_alias(ctx, close, true)?
      Ok(Step(pos: alias.pos, value: ast.FromSelect(ast.SelectSource(select: query.value, alias: alias.alias))))
    } else {
      let inner = parse_source(ctx, inside, depth + 1)?
      let close = expect_op(ctx, inner.pos, ")")?
      let alias = parse_optional_alias(ctx, close, true)?
      let attached = attach_alias(inner.value, alias)?
      Ok(Step(pos: alias.pos, value: attached))
    }
  } else {
    let first = parse_ident(ctx, pos)?
    var table = ast.TableName(schema: null, name: first.value)
    var p = first.pos
    if is_op(peek(ctx, p), ".") {
      let second = parse_ident(ctx, p + 1)?
      table = ast.TableName(schema: first.value, name: second.value)
      p = second.pos
    }
    if is_op(peek(ctx, p), "(") {
      var args: List[ast.Expr] = []
      var q = expect_op(ctx, p, "(")?
      if !is_op(peek(ctx, q), ")") {
        let first_arg = parse_expr(ctx, q, depth + 1)?
        args += [first_arg.value]
        q = first_arg.pos
        var more = true
        while more and is_op(peek(ctx, q), ",") {
          let item = parse_expr(ctx, q + 1, depth + 1)?
          args += [item.value]
          q = item.pos
        }
      }
      q = expect_op(ctx, q, ")")?
      let alias = parse_optional_alias(ctx, q, true)?
      Ok(Step(pos: alias.pos, value: ast.FromFunction(ast.FunctionSource(name: table, args: args, alias: alias.alias))))
    } else {
      let alias = parse_optional_alias(ctx, p, true)?
      let hint = parse_table_hint(ctx, alias.pos)?
      Ok(Step(pos: hint.pos, value: ast.FromTable(ast.TableSource(table: table, alias: alias.alias, hint: hint.value))))
    }
  }
}

pure join_modifier_code(tok: token.Tok) -> Int {
  if is_word(tok, "natural") {
    1
  } else if is_word(tok, "left") {
    2
  } else if is_word(tok, "right") {
    3
  } else if is_word(tok, "full") {
    4
  } else if is_word(tok, "inner") {
    5
  } else if is_word(tok, "cross") {
    6
  } else if is_word(tok, "outer") {
    7
  } else {
    0
  }
}

type JoinInfo = {present: Bool, pos: Int, natural: Bool, left: Bool, right: Bool, full: Bool, inner: Bool, cross: Bool, outer: Bool}

pure scan_join(ctx: Ctx, pos: Int) -> Result[JoinInfo, failure.DbError] {
  var q = pos
  var count = 0
  var natural = false
  var left = false
  var right = false
  var full = false
  var inner = false
  var cross = false
  var outer = false
  var names: List[Str] = []
  var mod_go = true
  while mod_go and count < 3 {
    let tok = peek(ctx, q)
    let code = join_modifier_code(tok)
    if code == 0 {
      mod_go = false
    } else {
      if code == 1 {
        natural = true
      } else if code == 2 {
        left = true
      } else if code == 3 {
        right = true
      } else if code == 4 {
        full = true
      } else if code == 5 {
        inner = true
      } else if code == 6 {
        cross = true
      } else {
        outer = true
      }
      names += [tok.text]
      q = q + 1
      count = count + 1
    }
  }
  let tok = peek(ctx, q)
  if count == 0 {
    if is_word(tok, "join") {
      Ok(JoinInfo(present: true, pos: q + 1, natural: false, left: false, right: false, full: false, inner: false, cross: false, outer: false))
    } else {
      Ok(JoinInfo(present: false, pos: pos, natural: false, left: false, right: false, full: false, inner: false, cross: false, outer: false))
    }
  } else if is_word(tok, "join") {
    let lateral = left or right or full
    let mixed = (inner or cross) and lateral
    let outer_bad = outer and !lateral
    if mixed or outer_bad {
      Err(failure.DbError.Sql(message: "unknown join type: " + names.join(" ")))
    } else {
      Ok(JoinInfo(present: true, pos: q + 1, natural: natural, left: left, right: right, full: full, inner: inner, cross: cross, outer: outer))
    }
  } else {
    Err(fail_at(tok))
  }
}

pure join_kind_of(info: JoinInfo) -> ast.JoinKind {
  if info.full {
    ast.FullJoin
  } else if info.left and info.right {
    ast.FullJoin
  } else if info.left {
    ast.LeftJoin
  } else if info.right {
    ast.RightJoin
  } else if info.cross {
    ast.CrossJoin
  } else {
    ast.InnerJoin
  }
}

type JoinConstraint = {pos: Int, on: ast.Expr?, using_columns: List[Str]}

pure parse_join_constraint(ctx: Ctx, pos: Int, depth: Int) -> Result[JoinConstraint, failure.DbError] {
  if is_word(peek(ctx, pos), "on") {
    let cond = parse_expr(ctx, pos + 1, depth + 1)?
    JoinConstraint(pos: cond.pos, on: cond.value, using_columns: [])
  } else if is_word(peek(ctx, pos), "using") {
    let open = expect_op(ctx, pos + 1, "(")?
    let first_col = parse_ident(ctx, open)?
    var columns: List[Str] = [first_col.value]
    var cp = first_col.pos
    var more = true
    while more and is_op(peek(ctx, cp), ",") {
      let col = parse_ident(ctx, cp + 1)?
      columns += [col.value]
      cp = col.pos
    }
    let close = expect_op(ctx, cp, ")")?
    JoinConstraint(pos: close, on: null, using_columns: columns)
  } else {
    JoinConstraint(pos: pos, on: null, using_columns: [])
  }
}

## Parses a FROM source tree including comma and keyword joins.
export pure parse_source(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.Source], failure.DbError] {
  if depth > ctx.limits.expression_depth {
    return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "expression tree is too large"))
  }
  let first = parse_source_primary(ctx, pos, depth)?
  var left = first.value
  var p = first.pos
  var go = true
  while go {
    let tok = peek(ctx, p)
    if is_op(tok, ",") {
      let right = parse_source_primary(ctx, p + 1, depth)?
      let cons = parse_join_constraint(ctx, right.pos, depth)?
      let join = ast.JoinSource(kind: ast.CrossJoin, natural: false, left: left, right: right.value, on: cons.on, using_columns: cons.using_columns, alias: null)
      left = ast.FromJoin(join)
      p = cons.pos
    } else {
      let info = scan_join(ctx, p)?
      if info.present {
        let right = parse_source_primary(ctx, info.pos, depth)?
        let cons = parse_join_constraint(ctx, right.pos, depth)?
        let join = ast.JoinSource(kind: join_kind_of(info), natural: info.natural, left: left, right: right.value, on: cons.on, using_columns: cons.using_columns, alias: null)
        left = ast.FromJoin(join)
        p = cons.pos
      } else {
        go = false
      }
    }
  }
  Ok(Step(pos: p, value: left))
}

pure parse_named_window(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.NamedWindow], failure.DbError] {
  let name = parse_ident(ctx, pos)?
  let after_as = expect_word(ctx, name.pos, "as")?
  let open = expect_op(ctx, after_as, "(")?
  let spec = parse_window_spec(ctx, open, depth)?
  let close = expect_op(ctx, spec.pos, ")")?
  Ok(Step(pos: close, value: ast.NamedWindow(name: name.value, spec: spec.value)))
}

pure parse_window_clause(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[List[ast.NamedWindow]], failure.DbError] {
  let after = expect_word(ctx, pos, "window")?
  let first = parse_named_window(ctx, after, depth)?
  var items: List[ast.NamedWindow] = [first.value]
  var p = first.pos
  var more = true
  while more and is_op(peek(ctx, p), ",") {
    let item = parse_named_window(ctx, p + 1, depth)?
    items += [item.value]
    p = item.pos
  }
  Ok(Step(pos: p, value: items))
}

pure parse_select_core(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.SelectCore], failure.DbError] {
  let p0 = expect_word(ctx, pos, "select")?
  var p = p0
  var distinct = false
  if is_word(peek(ctx, p), "distinct") {
    distinct = true
    p = p + 1
  } else if is_word(peek(ctx, p), "all") {
    p = p + 1
  }
  let columns = parse_output_list(ctx, p, depth)?
  if columns.value.len() > ctx.limits.columns {
    return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many columns"))
  }
  p = columns.pos
  var source: ast.Source? = null
  if is_word(peek(ctx, p), "from") {
    let src = parse_source(ctx, p + 1, depth)?
    source = src.value
    p = src.pos
  }
  var filter: ast.Expr? = null
  if is_word(peek(ctx, p), "where") {
    let cond = parse_expr(ctx, p + 1, depth)?
    filter = cond.value
    p = cond.pos
  }
  var group_by: List[ast.Expr] = []
  if is_word(peek(ctx, p), "group") {
    let after_by = expect_word(ctx, p + 1, "by")?
    let first = parse_expr(ctx, after_by, depth)?
    group_by += [first.value]
    p = first.pos
    var more = true
    while more and is_op(peek(ctx, p), ",") {
      let item = parse_expr(ctx, p + 1, depth)?
      group_by += [item.value]
      p = item.pos
    }
  }
  var having: ast.Expr? = null
  if is_word(peek(ctx, p), "having") {
    let cond = parse_expr(ctx, p + 1, depth)?
    having = cond.value
    p = cond.pos
  }
  var windows: List[ast.NamedWindow] = []
  if is_word(peek(ctx, p), "window") {
    let listed = parse_window_clause(ctx, p, depth)?
    windows = listed.value
    p = listed.pos
  }
  let core = ast.SelectCore(distinct: distinct, columns: columns.value, source: source, filter: filter, group_by: group_by, having: having, windows: windows)
  Ok(Step(pos: p, value: core))
}

pure parse_values_body(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.SelectBody], failure.DbError] {
  let p0 = expect_word(ctx, pos, "values")?
  let open = expect_op(ctx, p0, "(")?
  let first = parse_expr(ctx, open, depth)?
  var row: List[ast.Expr] = [first.value]
  var p = first.pos
  var more = true
  while more and is_op(peek(ctx, p), ",") {
    let item = parse_expr(ctx, p + 1, depth)?
    row += [item.value]
    p = item.pos
  }
  p = expect_op(ctx, p, ")")?
  var rows: List[List[ast.Expr]] = [row]
  if row.len() > ctx.limits.columns {
    return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many columns"))
  }
  var next_row = true
  while next_row and is_op(peek(ctx, p), ",") {
    let open2 = expect_op(ctx, p + 1, "(")?
    let first2 = parse_expr(ctx, open2, depth)?
    var row2: List[ast.Expr] = [first2.value]
    var q = first2.pos
    var more2 = true
    while more2 and is_op(peek(ctx, q), ",") {
      let item2 = parse_expr(ctx, q + 1, depth)?
      row2 += [item2.value]
      q = item2.pos
    }
    q = expect_op(ctx, q, ")")?
    if row2.len() > ctx.limits.columns {
      return Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many columns"))
    }
    rows += [row2]
    p = q
  }
  Ok(Step(pos: p, value: ast.Values(rows)))
}

pure parse_select_term(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.SelectBody], failure.DbError] {
  if is_word(peek(ctx, pos), "values") {
    parse_values_body(ctx, pos, depth)
  } else if is_word(peek(ctx, pos), "select") {
    let core = parse_select_core(ctx, pos, depth)?
    Ok(Step(pos: core.pos, value: ast.Core(core.value)))
  } else {
    Err(fail_at(peek(ctx, pos)))
  }
}

pure parse_select_compound(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.SelectBody], failure.DbError] {
  let first = parse_select_term(ctx, pos, depth)?
  var body = first.value
  var p = first.pos
  var terms = 1
  var go = true
  while go {
    let tok = peek(ctx, p)
    var op: ast.CompoundOp? = null
    var next_pos = p
    if is_word(tok, "union") {
      if is_word(peek(ctx, p + 1), "all") {
        op = ast.UnionAll
        next_pos = p + 2
      } else {
        op = ast.UnionDistinct
        next_pos = p + 1
      }
    } else if is_word(tok, "intersect") {
      op = ast.Intersect
      next_pos = p + 1
    } else if is_word(tok, "except") {
      op = ast.Except
      next_pos = p + 1
    }
    if op == null {
      go = false
    } else {
      terms = terms + 1
      if terms > ctx.limits.compound_terms {
        return Err(failure.DbError.ResourceLimit(limit: "compound_terms", message: "too many terms in compound SELECT"))
      }
      let right = parse_select_term(ctx, next_pos, depth)?
      let compound_op = op ?? ast.UnionDistinct
      body = ast.Compound(compound_op, body, right.value)
      p = right.pos
    }
  }
  Ok(Step(pos: p, value: body))
}

## Parses a WITH clause starting at its WITH keyword.
export pure parse_with_clause(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.WithClause], failure.DbError] {
  let after_with = expect_word(ctx, pos, "with")?
  var p = after_with
  var recursive = false
  if is_word(peek(ctx, p), "recursive") {
    recursive = true
    p = p + 1
  }
  let first_name = parse_ident(ctx, p)?
  var first_columns: List[Str] = []
  var q = first_name.pos
  if is_op(peek(ctx, q), "(") {
    let after_open = expect_op(ctx, q, "(")?
    let col = parse_ident(ctx, after_open)?
    first_columns += [col.value]
    q = col.pos
    var col_more = true
    while col_more and is_op(peek(ctx, q), ",") {
      let c = parse_ident(ctx, q + 1)?
      first_columns += [c.value]
      q = c.pos
    }
    q = expect_op(ctx, q, ")")?
  }
  let after_as = expect_word(ctx, q, "as")?
  var materialize: ast.Materialize = ast.MaterializeDefault
  var m = after_as
  if is_word(peek(ctx, m), "materialized") {
    materialize = ast.Materialized
    m = m + 1
  } else if is_word(peek(ctx, m), "not") and is_word(peek(ctx, m + 1), "materialized") {
    materialize = ast.NotMaterialized
    m = m + 2
  }
  let body_open = expect_op(ctx, m, "(")?
  let body_query = parse_select(ctx, body_open, depth + 1, null)?
  let body_close = expect_op(ctx, body_query.pos, ")")?
  let first_cte = ast.Cte(name: first_name.value, columns: first_columns, materialize: materialize, body: ast.CteSelect(body_query.value))
  var ctes: List[ast.Cte] = [first_cte]
  p = body_close
  var more = true
  while more and is_op(peek(ctx, p), ",") {
    let cte_name = parse_ident(ctx, p + 1)?
    var cte_columns: List[Str] = []
    var r = cte_name.pos
    if is_op(peek(ctx, r), "(") {
      let after_open = expect_op(ctx, r, "(")?
      let col = parse_ident(ctx, after_open)?
      cte_columns += [col.value]
      r = col.pos
      var col_more = true
      while col_more and is_op(peek(ctx, r), ",") {
        let c = parse_ident(ctx, r + 1)?
        cte_columns += [c.value]
        r = c.pos
      }
      r = expect_op(ctx, r, ")")?
    }
    let cte_as = expect_word(ctx, r, "as")?
    var cte_mat: ast.Materialize = ast.MaterializeDefault
    var cm = cte_as
    if is_word(peek(ctx, cm), "materialized") {
      cte_mat = ast.Materialized
      cm = cm + 1
    } else if is_word(peek(ctx, cm), "not") and is_word(peek(ctx, cm + 1), "materialized") {
      cte_mat = ast.NotMaterialized
      cm = cm + 2
    }
    let open2 = expect_op(ctx, cm, "(")?
    let query2 = parse_select(ctx, open2, depth + 1, null)?
    let close2 = expect_op(ctx, query2.pos, ")")?
    ctes += [ast.Cte(name: cte_name.value, columns: cte_columns, materialize: cte_mat, body: ast.CteSelect(query2.value))]
    p = close2
  }
  Ok(Step(pos: p, value: ast.WithClause(recursive: recursive, tables: ctes)))
}

pure body_ends_values(body: ast.SelectBody) -> Bool {
  match body {
    ast.Values(_) => true,
    ast.Compound(_, _, right) => body_ends_values(right),
    else => false
  }
}

## Parses a complete SELECT query, optionally with an already parsed WITH clause.
export pure parse_select(ctx: Ctx, pos: Int, depth: Int, with_clause: ast.WithClause?) -> Result[Step[ast.Select], failure.DbError] {
  if depth > ctx.limits.expression_depth {
    return Err(failure.DbError.ResourceLimit(limit: "expression_depth", message: "expression tree is too large"))
  }
  var p = pos
  var with_value = with_clause
  if with_value == null and is_word(peek(ctx, p), "with") {
    let parsed_with = parse_with_clause(ctx, p, depth + 1)?
    with_value = parsed_with.value
    p = parsed_with.pos
  }
  let body = parse_select_compound(ctx, p, depth)?
  p = body.pos
  let next_body_tok = peek(ctx, p)
  if body_ends_values(body.value) and (is_word(next_body_tok, "order") or is_word(next_body_tok, "limit")) {
    return Err(fail_at(next_body_tok))
  }
  var order_by: List[ast.OrderTerm] = []
  if is_word(peek(ctx, p), "order") {
    let ordered = parse_order_by(ctx, p, depth)?
    order_by = ordered.value
    p = ordered.pos
  }
  var limit: ast.Expr? = null
  var offset: ast.Expr? = null
  if is_word(peek(ctx, p), "limit") {
    let bounds = parse_limit_offset(ctx, p, depth)?
    limit = bounds.value.limit
    offset = bounds.value.offset
    p = bounds.pos
  }
  let query = ast.Select(with_clause: with_value, body: body.value, order_by: order_by, limit: limit, offset: offset)
  Ok(Step(pos: p, value: query))
}

## Parses one standalone SQL expression from text.
export pure parse_expression(text: Str, limits: transaction.Limits) -> Result[ast.Expr, failure.DbError] {
  let ctx = make_ctx(text, limits)?
  let first = peek(ctx, 0)
  if first.kind == token.Eof {
    return Err(fail_at(first))
  }
  let expr = parse_expr(ctx, 0, 1)?
  let after = peek(ctx, expr.pos)
  if after.kind == token.Eof {
    Ok(expr.value)
  } else {
    Err(fail_at(after))
  }
}

## Parses an ORDER BY clause.
export pure parse_order_by(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[List[ast.OrderTerm]], failure.DbError] {
  let after_order = expect_word(ctx, pos, "order")?
  let p0 = expect_word(ctx, after_order, "by")?
  let first = parse_ordering_term(ctx, p0, depth)?
  var items: List[ast.OrderTerm] = [first.value]
  var p = first.pos
  var more = true
  while more and is_op(peek(ctx, p), ",") {
    let item = parse_ordering_term(ctx, p + 1, depth)?
    items += [item.value]
    p = item.pos
  }
  Ok(Step(pos: p, value: items))
}

## Parses an optional LIMIT and OFFSET clause.
export pure parse_limit_offset(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[LimitOffset], failure.DbError] {
  let p0 = expect_word(ctx, pos, "limit")?
  let first = parse_expr(ctx, p0, depth)?
  var limit_expr: ast.Expr? = first.value
  var offset_expr: ast.Expr? = null
  var p = first.pos
  if is_op(peek(ctx, p), ",") {
    let second = parse_expr(ctx, p + 1, depth)?
    offset_expr = first.value
    limit_expr = second.value
    p = second.pos
  } else if is_word(peek(ctx, p), "offset") {
    let second = parse_expr(ctx, p + 1, depth)?
    offset_expr = second.value
    p = second.pos
  }
  Ok(Step(pos: p, value: LimitOffset(limit: limit_expr, offset: offset_expr)))
}

pure alias_stop(tok: token.Tok, table_level: Bool) -> Bool {
  let word = token.fold(tok.text)
  var stops = ["from", "where", "group", "having", "window", "order", "limit", "union", "intersect", "except"]
  if table_level {
    stops = stops + ["on", "using", "join", "inner", "left", "right", "full", "cross", "outer", "natural", "indexed", "not", "set", "returning", "do", "values"]
  }
  word in stops
}

type AliasStep = {alias: Str?, pos: Int}

pure parse_optional_alias(ctx: Ctx, pos: Int, table_level: Bool) -> Result[AliasStep, failure.DbError] {
  if is_word(peek(ctx, pos), "as") {
    let name = parse_ident(ctx, pos + 1)?
    let opt: Str? = name.value
    Ok(AliasStep(alias: opt, pos: name.pos))
  } else {
    let tok = peek(ctx, pos)
    let name = ident_text(tok)
    if name != null and !alias_stop(tok, table_level) {
      let opt: Str? = name ?? ""
      Ok(AliasStep(alias: opt, pos: pos + 1))
    } else {
      Ok(AliasStep(alias: null, pos: pos))
    }
  }
}

## The source text between two tokens, without surrounding space but with any comments.
export pure text_between(ctx: Ctx, open_tok: Int, close_tok: Int) -> Str {
  let start = peek(ctx, open_tok).end
  ctx.text.byte_slice(offset: start, length: peek(ctx, close_tok).start - start).trim()
}

pure default_source_text(ctx: Ctx, expr: ast.Expr, start_tok: Int, end_tok: Int) -> Str {
  match expr {
    ast.Column(reference) => reference.name,
    else => {
      let first = peek(ctx, start_tok)
      let last = peek(ctx, end_tok - 1)
      ctx.text.byte_slice(offset: first.start, length: last.end - first.start)
    }
  }
}

pure parse_output_item(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.OutputColumn], failure.DbError] {
  let tok = peek(ctx, pos)
  if is_op(tok, "*") {
    Ok(Step(pos: pos + 1, value: ast.AllColumns))
  } else if ident_text(tok) != null and is_op(peek(ctx, pos + 1), ".") and is_op(peek(ctx, pos + 2), "*") {
    let name = ident_text(tok) ?? ""
    Ok(Step(pos: pos + 3, value: ast.TableColumns(name)))
  } else {
    let expr = parse_expr(ctx, pos, depth)?
    let source_text = default_source_text(ctx, expr.value, pos, expr.pos)
    let alias_step = parse_optional_alias(ctx, expr.pos, false)?
    let out_expr = ast.OutputExpr(expr: expr.value, alias: alias_step.alias, source_text: source_text)
    Ok(Step(pos: alias_step.pos, value: ast.Output(out_expr)))
  }
}

pure parse_output_list(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[List[ast.OutputColumn]], failure.DbError] {
  let first = parse_output_item(ctx, pos, depth)?
  var items: List[ast.OutputColumn] = [first.value]
  var p = first.pos
  var more = true
  while more and is_op(peek(ctx, p), ",") {
    let item = parse_output_item(ctx, p + 1, depth)?
    items += [item.value]
    p = item.pos
  }
  Ok(Step(pos: p, value: items))
}

## Parses a RETURNING clause.
export pure parse_returning(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[List[ast.OutputColumn]], failure.DbError] {
  let after = expect_word(ctx, pos, "returning")?
  let columns = parse_output_list(ctx, after, depth)?
  if columns.value.len() > ctx.limits.columns {
    Err(failure.DbError.ResourceLimit(limit: "columns", message: "too many columns"))
  } else {
    Ok(columns)
  }
}

## Parses one indexed column of an index or key constraint.
export pure parse_indexed_column(ctx: Ctx, pos: Int, depth: Int) -> Result[Step[ast.IndexedColumn], failure.DbError] {
  let expr = parse_expr(ctx, pos, depth)?
  var value = expr.value
  var collation: Str? = null
  match value {
    ast.Collate(inner, name) => {
      collation = name
      value = inner
    },
    else => ()
  }
  var p = expr.pos
  var descending = false
  if is_word(peek(ctx, p), "asc") {
    p = p + 1
  } else if is_word(peek(ctx, p), "desc") {
    descending = true
    p = p + 1
  }
  Ok(Step(pos: p, value: ast.IndexedColumn(expr: value, collation: collation, descending: descending)))
}
