##! Random constant-expression AST printer round-trip check against the reference.

use src.contracts.ast
use src.contracts.transaction
use src.contracts.value
use src.sql.parser
use sqlite

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 1000000, expression_depth: 100, compound_terms: 100, columns: 100, parameters: 100, trigger_depth: 10, dirty_pages: 100, sort_rows: 100)
}

pure print_real(number: Float) -> Str {
  let text = f"{number}"
  if text.find("Infinity") != null {
    "9e999"
  } else if text.find("NaN") != null {
    "0.0"
  } else if text.find(".") == null and text.find("e") == null and text.find("E") == null {
    text + ".0"
  } else {
    text
  }
}

pure print_text(raw: Bytes) -> Str {
  let text = raw.utf8() ?? ""
  var out = "'"
  for character in text {
    if character == "'" {
      out = out + "''"
    } else {
      out = out + character
    }
  }
  out + "'"
}

pure print_value(v: value.Value) -> Str {
  match v {
    value.SqlNull => "NULL",
    value.SqlInt(number) => f"{number}",
    value.SqlReal(number) => print_real(number),
    value.SqlText(raw) => print_text(raw),
    value.SqlBlob(raw) => "X'" + raw.hex() + "'"
  }
}

pure binary_symbol(op: ast.BinaryOp) -> Str {
  match op {
    ast.Concat => "||",
    ast.Multiply => "*",
    ast.Divide => "/",
    ast.Remainder => "%",
    ast.Add => "+",
    ast.Subtract => "-",
    ast.BitAnd => "&",
    ast.BitOr => "|",
    ast.ShiftLeft => "<<",
    ast.ShiftRight => ">>",
    ast.Less => "<",
    ast.LessEqual => "<=",
    ast.Greater => ">",
    ast.GreaterEqual => ">=",
    ast.Equal => "=",
    ast.NotEqual => "!=",
    ast.Is => "IS",
    ast.IsNot => "IS NOT",
    ast.LogicalAnd => "AND",
    ast.LogicalOr => "OR",
    ast.JsonExtract => "->",
    ast.JsonExtractText => "->>"
  }
}

pure pattern_symbol(op: ast.PatternOp) -> Str {
  match op {
    ast.Like => "LIKE",
    ast.Glob => "GLOB",
    ast.Regexp => "REGEXP",
    ast.Match => "MATCH"
  }
}

pure print_unary(op: ast.UnaryOp, inner: ast.Expr) -> Str {
  let body = print_expr(inner)
  match op {
    ast.Negate => "(-" + body + ")",
    ast.Identity => "(+" + body + ")",
    ast.BitNot => "(~" + body + ")",
    ast.LogicalNot => "(NOT " + body + ")",
    ast.IsNullTest => "(" + body + " ISNULL)",
    ast.NotNullTest => "(" + body + " NOTNULL)"
  }
}

pure print_pattern(test: ast.PatternTest) -> Str {
  let negative = if test.negated { " NOT" } else { "" }
  let esc = test.escape
  let esc_text = if esc == null {
    ""
  } else {
    " ESCAPE " + print_expr(esc ?? ast.Literal(value.SqlNull))
  }
  "(" + print_expr(test.subject) + negative + " " + pattern_symbol(test.op) + " " + print_expr(test.pattern) + esc_text + ")"
}

pure print_between(range: ast.RangeTest) -> Str {
  let negative = if range.negated { " NOT" } else { "" }
  "(" + print_expr(range.subject) + negative + " BETWEEN " + print_expr(range.low) + " AND " + print_expr(range.high) + ")"
}

pure print_expr_list(items: List[ast.Expr]) -> Str {
  var out = ""
  var i = 0
  while i < items.len() {
    if i > 0 {
      out = out + ", "
    }
    out = out + print_expr(items[i])
    i = i + 1
  }
  out
}

pure print_in(test: ast.InTest) -> Str {
  let negative = if test.negated { " NOT" } else { "" }
  match test.source {
    ast.InList(items) => "(" + print_expr(test.subject) + negative + " IN (" + print_expr_list(items) + "))",
    else => "(" + print_expr(test.subject) + negative + " IN (NULL))"
  }
}

pure print_case(node: ast.CaseExpr) -> Str {
  var out = "(CASE"
  if node.subject != null {
    out = out + " " + print_expr(node.subject ?? ast.Literal(value.SqlNull))
  }
  var i = 0
  while i < node.arms.len() {
    out = out + " WHEN " + print_expr(node.arms[i].condition) + " THEN " + print_expr(node.arms[i].result)
    i = i + 1
  }
  if node.otherwise != null {
    out = out + " ELSE " + print_expr(node.otherwise ?? ast.Literal(value.SqlNull))
  }
  out + " END)"
}

pure print_function(call: ast.FunctionCall) -> Str {
  var body = ""
  if call.distinct {
    body = "DISTINCT "
  }
  if call.star {
    body = body + "*"
  } else {
    body = body + print_expr_list(call.args)
  }
  call.name + "(" + body + ")"
}

pure print_expr(expr: ast.Expr) -> Str {
  match expr {
    ast.Literal(v) => print_value(v),
    ast.Boolean(word) => if word { "TRUE" } else { "FALSE" },
    ast.Unary(op, inner) => print_unary(op, inner),
    ast.Binary(op, left, right) => "(" + print_expr(left) + " " + binary_symbol(op) + " " + print_expr(right) + ")",
    ast.Pattern(test) => print_pattern(test),
    ast.Between(range) => print_between(range),
    ast.In(test) => print_in(test),
    ast.Collate(inner, name) => "(" + print_expr(inner) + " COLLATE " + name + ")",
    ast.Cast(inner, type_name) => "(CAST(" + print_expr(inner) + " AS " + type_name + "))",
    ast.Case(node) => print_case(node),
    ast.Function(call) => print_function(call),
    ast.RowValue(items) => "(" + print_expr_list(items) + ")",
    else => "NULL"
  }
}

const ATOM_TEXTS: List[Str] = ["", "a", "abc", "Hello", "x y", "123", "AbC", "row"]
const BLOB_TEXTS: List[Str] = ["x''", "x'00'", "x'00ff'", "x'0102'"]
const BIN_OPS: List[Str] = ["+", "-", "*", "/", "%", "||", "&", "|", "<", "<=", ">", ">=", "=", "!=", "IS", "IS NOT", "AND", "OR", "IS DISTINCT FROM", "IS NOT DISTINCT FROM"]
const COLLATIONS: List[Str] = ["binary", "nocase", "rtrim"]
const CAST_TYPES: List[Str] = ["TEXT", "INTEGER", "REAL", "NUMERIC", "BLOB"]
const FUNC_1: List[Str] = ["abs", "length", "upper", "lower", "typeof", "hex", "quote", "round"]
const FUNC_2: List[Str] = ["coalesce", "ifnull", "nullif", "min", "max", "substr", "instr"]

type RandStep = {state: Int, value: Int}
type GenStep = {state: Int, text: Str}

pure next_rand(state: Int) -> RandStep {
  let next_state = (state * 1103515245 + 12345) % 2147483647
  let safe = if next_state <= 0 { 1 } else { next_state }
  RandStep(state: safe, value: safe)
}

pure gen_atom(seed: Int) -> GenStep {
  let first = next_rand(seed)
  let choice = first.value % 7
  if choice == 0 {
    let second = next_rand(first.state)
    let number = (second.value % 21) - 10
    GenStep(state: second.state, text: f"{number}")
  } else if choice == 1 {
    let second = next_rand(first.state)
    let whole = (second.value % 21) - 10
    let fraction = second.value % 1000
    GenStep(state: second.state, text: f"{whole}.{fraction}")
  } else if choice == 2 {
    let second = next_rand(first.state)
    let raw = ATOM_TEXTS[second.value % ATOM_TEXTS.len()]
    GenStep(state: second.state, text: "'" + raw + "'")
  } else if choice == 3 {
    GenStep(state: first.state, text: "NULL")
  } else if choice == 4 {
    let second = next_rand(first.state)
    GenStep(state: second.state, text: BLOB_TEXTS[second.value % BLOB_TEXTS.len()])
  } else if choice == 5 {
    let second = next_rand(first.state)
    GenStep(state: second.state, text: if second.value % 2 == 0 { "TRUE" } else { "FALSE" })
  } else {
    let second = next_rand(first.state)
    let number = (second.value % 7) - 3
    GenStep(state: second.state, text: f"{number}")
  }
}

pure gen_binary(seed: Int, depth: Int) -> GenStep {
  let first = next_rand(seed)
  let op = BIN_OPS[first.value % BIN_OPS.len()]
  let left = gen_expr(first.state, depth)
  let right = gen_expr(left.state, depth)
  GenStep(state: right.state, text: left.text + " " + op + " " + right.text)
}

pure gen_unary(seed: Int, depth: Int) -> GenStep {
  let first = next_rand(seed)
  let choice = first.value % 6
  let child = gen_expr(first.state, depth)
  if choice == 0 {
    GenStep(state: child.state, text: "(- (" + child.text + "))")
  } else if choice == 1 {
    GenStep(state: child.state, text: "(+ (" + child.text + "))")
  } else if choice == 2 {
    GenStep(state: child.state, text: "(~ (" + child.text + "))")
  } else if choice == 3 {
    GenStep(state: child.state, text: "(NOT (" + child.text + "))")
  } else if choice == 4 {
    GenStep(state: child.state, text: "((" + child.text + ") ISNULL)")
  } else {
    GenStep(state: child.state, text: "((" + child.text + ") NOTNULL)")
  }
}

pure gen_pattern(seed: Int, depth: Int) -> GenStep {
  let first = next_rand(seed)
  let choice = first.value % 4
  let subject = gen_expr(first.state, depth)
  let pattern = gen_expr(subject.state, depth)
  let op = if choice == 0 or choice == 2 { "LIKE" } else { "GLOB" }
  let negative = if choice >= 2 { "NOT " } else { "" }
  let escape = if op == "LIKE" and choice == 2 { " ESCAPE '#'" } else { "" }
  GenStep(state: pattern.state, text: "((" + subject.text + ") " + negative + op + " (" + pattern.text + ")" + escape + ")")
}

pure gen_between(seed: Int, depth: Int) -> GenStep {
  let first = next_rand(seed)
  let negative = if first.value % 2 == 0 { " NOT" } else { "" }
  let subject = gen_expr(first.state, depth)
  let low = gen_expr(subject.state, depth)
  let high = gen_expr(low.state, depth)
  GenStep(state: high.state, text: "((" + subject.text + ")" + negative + " BETWEEN (" + low.text + ") AND (" + high.text + "))")
}

pure gen_in(seed: Int, depth: Int) -> GenStep {
  let first = next_rand(seed)
  let negative = if first.value % 3 == 0 { " NOT" } else { "" }
  let count = 1 + (first.value % 3)
  let subject = gen_expr(first.state, depth)
  var state = subject.state
  var items = ""
  var i = 0
  while i < count {
    let item = gen_expr(state, depth)
    state = item.state
    if i > 0 {
      items = items + ", "
    }
    items = items + "(" + item.text + ")"
    i = i + 1
  }
  GenStep(state: state, text: "((" + subject.text + ")" + negative + " IN (" + items + "))")
}

pure gen_collate(seed: Int, depth: Int) -> GenStep {
  let first = next_rand(seed)
  let collation = COLLATIONS[first.value % COLLATIONS.len()]
  let child = gen_expr(first.state, depth)
  GenStep(state: child.state, text: "((" + child.text + ") COLLATE " + collation + ")")
}

pure gen_cast(seed: Int, depth: Int) -> GenStep {
  let first = next_rand(seed)
  let type_name = CAST_TYPES[first.value % CAST_TYPES.len()]
  let child = gen_expr(first.state, depth)
  GenStep(state: child.state, text: "CAST((" + child.text + ") AS " + type_name + ")")
}

pure gen_case(seed: Int, depth: Int) -> GenStep {
  let first = next_rand(seed)
  let condition = gen_expr(first.state, depth)
  let result = gen_expr(condition.state, depth)
  let otherwise = gen_expr(result.state, depth)
  GenStep(state: otherwise.state, text: "CASE WHEN (" + condition.text + ") THEN (" + result.text + ") ELSE (" + otherwise.text + ") END")
}

pure gen_function(seed: Int, depth: Int) -> GenStep {
  let first = next_rand(seed)
  let family = first.value % 3
  if family == 0 {
    let name = FUNC_1[first.value % FUNC_1.len()]
    let arg = gen_expr(first.state, depth)
    GenStep(state: arg.state, text: name + "((" + arg.text + "))")
  } else if family == 1 {
    let name = FUNC_2[first.value % FUNC_2.len()]
    let arg1 = gen_expr(first.state, depth)
    let arg2 = gen_expr(arg1.state, depth)
    GenStep(state: arg2.state, text: name + "((" + arg1.text + "), (" + arg2.text + "))")
  } else {
    let arg1 = gen_expr(first.state, depth)
    let arg2 = gen_expr(arg1.state, depth)
    let arg3 = gen_expr(arg2.state, depth)
    GenStep(state: arg3.state, text: "replace((" + arg1.text + "), (" + arg2.text + "), (" + arg3.text + "))")
  }
}

pure gen_expr(seed: Int, depth: Int) -> GenStep {
  if depth <= 0 {
    gen_atom(seed)
  } else {
    let first = next_rand(seed)
    let choice = first.value % 14
    if choice <= 1 {
      gen_atom(first.state)
    } else if choice <= 4 {
      gen_binary(first.state, depth - 1)
    } else if choice == 5 {
      gen_unary(first.state, depth - 1)
    } else if choice == 6 {
      gen_pattern(first.state, depth - 1)
    } else if choice == 7 {
      gen_between(first.state, depth - 1)
    } else if choice == 8 {
      gen_in(first.state, depth - 1)
    } else if choice == 9 {
      gen_collate(first.state, depth - 1)
    } else if choice == 10 {
      gen_cast(first.state, depth - 1)
    } else if choice == 11 {
      gen_case(first.state, depth - 1)
    } else if choice == 12 {
      gen_function(first.state, depth - 1)
    } else {
      gen_binary(first.state, depth - 1)
    }
  }
}

proc main() {
  let limits = lim()
  let db = sqlite.memory()?
  var seed = 8112026
  var count = 0
  var failures = 0
  var shown = 0
  while count < 3000 {
    let first = next_rand(seed)
    seed = first.state
    let depth = 1 + (first.value % 4)
    let generated = gen_expr(seed, depth)
    seed = generated.state
    count = count + 1
    let original = generated.text
    match parser.parse_expression(original, limits) {
      Ok(expr) => {
        let printed = print_expr(expr)
        let query = "SELECT typeof((" + original + ")) = typeof((" + printed + ")) AND quote((" + original + ")) = quote((" + printed + "))"
        match db.query(query) {
          Ok(rows) => {
            let cell = rows.rows[0][0]
            let ok = cell == 1
            if !ok {
              failures = failures + 1
              if shown < 20 {
                print f"MISMATCH original={original} printed={printed}"
                shown = shown + 1
              }
            }
          },
          Err(e) => {
            failures = failures + 1
            if shown < 20 {
              print f"EVAL-ERR original={original} printed={printed} :: {e.message}"
              shown = shown + 1
            }
          }
        }
      },
      Err(_) => {
        failures = failures + 1
        if shown < 20 {
          print f"PARSE-ERR original={original}"
          shown = shown + 1
        }
      }
    }
  }
  print f"roundtrip expressions {count}: failures {failures}"
  if failures > 0 {
    fail "roundtrip failures"
  }
  print "roundtrip all equal type and value"
}
