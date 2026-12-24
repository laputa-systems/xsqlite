enum Expr {
  Num(Int),
  Add(Expr, Expr),
  Neg(Expr),
  Mul(Expr, Expr),
}
pure eval(e: Expr) -> Int {
  match e {
    Num(n) => n
    Add(a, b) => eval(a) + eval(b)
    Neg(a) => -eval(a)
    Mul(a, b) => eval(a) * eval(b)
  }
}
let tree = Add(Mul(Num(3), Num(4)), Neg(Num(5)))
assert eval(tree) == 7, "recursive enum AST evaluates"
assert eval(Neg(Neg(Num(9)))) == 9, "nested recursive enum"
let expr_list: List[Expr] = [Num(1), Add(Num(1), Num(2))]
assert expr_list.len() == 2 and eval(expr_list[1]) == 3, "recursive enum in collection"

enum Token: Str {
  Select = "SELECT",
  Insert = "INSERT",
  Empty = "",
}
pure token_text(t: Token) -> Str {
  match t {
    Select => "select"
    Insert => "insert"
    Empty => "empty"
  }
}
assert token_text(Select) == "select", "enum payload-free branch"
assert token_text(Empty) == "empty", "enum empty string branch"
let tok = json.decode("\"INSERT\"")?.require(Token)?
assert token_text(tok) == "insert", "Str-backed enum schema conversion"

type IntOp = pure(a: Int, b: Int) -> Int
type Op = {name: Str, apply: IntOp}
pure add(a: Int, b: Int) -> Int { a + b }
pure mul(a: Int, b: Int) -> Int { a * b }
pure sub(a: Int, b: Int) -> Int { a - b }
let ops: List[Op] = [
  Op(name: "add", apply: add),
  Op(name: "mul", apply: mul),
  Op(name: "sub", apply: sub),
]
let chosen: IntOp = if args.len() > 1000 { mul } else { add }
assert chosen(3, 4) == 7, "runtime-selected callable dispatch"
var dispatched_total = 0
for op in ops {
  dispatched_total += op.apply(6, 2)
}
assert dispatched_total == 8 + 12 + 4, "record callable fields dispatch"

type Row = {id: Int, name: Str}
let dir = p".work/tmp/probes/language"
dir.mkdir() ?? { |_| () }
let marker = dir / "stream_cleanup.txt"
marker.unlink() ?? { |_| () }
stream rows() [fs, error] -> Stream[Row] {
  defer { marker.write("cleaned") ?? { |_| () } }
  yield Row(id: 1, name: "alpha")
  yield Row(id: 2, name: "beta")
  yield Row(id: 3, name: "gamma")
}
let first_two = collect {
  for row in rows() {
    yield row when row.id <= 2
  }
}
assert first_two.len() == 2, "stream yields rows"
assert first_two[0].name == "alpha" and first_two[1].id == 2, "stream row fields"
assert marker.read_text()? == "cleaned", "stream early exit runs producer defer"
marker.unlink() ?? { |_| () }
let pipeline_rows = rows() |> map { .id * 10 } |> take(2) |> collect
assert pipeline_rows.len() == 2 and pipeline_rows[0] == 10 and pipeline_rows[1] == 20, "stream pipeline map/take/collect"
var early_sum = 0
for row in rows() {
  early_sum += row.id
  break when row.id == 2
}
assert early_sum == 3, "stream break stops early"
assert marker.read_text()? == "cleaned", "stream break runs producer defer"

error StoreError =
  Busy(wait_ms: Int) : WouldBlock |
  Corrupt(page: Int, detail: Str) : InvalidData |
  Gone : NotFound
pure parse(n: Int) -> Result[Int, StoreError] {
  if n < 0 { return Err(StoreError.Corrupt(page: 0, detail: "negative")) }
  if n == 0 { return Err(StoreError.Busy(wait_ms: 5)) }
  if n == 1 { return Err(StoreError.Gone("missing")) }
  Ok(n * 2)
}
let busy = parse(0)
assert busy is Err(_), "error family returns Err"
if let Err(e) = busy {
  assert e is WouldBlock, "error variant facet WouldBlock"
  assert e.message == "StoreError.Busy", "payload error default message is family.variant"
}
let corrupt = parse(-1)
if let Err(e) = corrupt {
  assert e is InvalidData, "error variant facet InvalidData"
  assert (e.errno ?? -1) == -1, "declared error has no errno"
}
let gone = parse(1)
if let Err(e) = gone {
  assert e is NotFound, "error variant facet NotFound"
  assert e.message == "missing", "payload-free variant carries message"
}
let ok = parse(3)
assert ok == Ok(6), "error family success"
let matched = match corrupt {
  Ok(_) => "ok"
  Err(StoreError.Corrupt {page, detail}) => f"corrupt {page} {detail}"
  Err(_) => "other"
}
assert matched == "corrupt 0 negative", "error family pattern payload"
error OuterError = Wrapped(detail: Str)
proc translate(r: Result[Int, StoreError]) -> Result[Int, OuterError] {
  match r {
    Ok(v) => Ok(v)
    Err(e) => Err(OuterError.Wrapped("outer"), cause: e)
  }
}
let wrapped = translate(parse(0))
let outer_detail = match wrapped {
  Ok(_) => "ok"
  Err(OuterError.Wrapped {detail}) => detail
  Err(_) => "other"
}
assert outer_detail == "outer", "translated error keeps outer payload with cause"

print "language_probe: recursive enum AST, enums, dynamic dispatch, streams with cleanup, error families"
