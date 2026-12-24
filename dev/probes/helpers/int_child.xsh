error HelperError = BadOp(op: Str)
proc compute(op: Str, a: Int, b: Int) -> Result[Int, HelperError] {
  match op {
    "add" => Ok(a + b)
    "sub" => Ok(a - b)
    "mul" => Ok(a * b)
    "neg" => Ok(-a)
    "div" => Ok(a / b)
    "rem" => Ok(a % b)
    "shl" => Ok(a.word_shl(b))
    "shr" => Ok(a.word_shr(b))
    "sar" => Ok(a.word_sar(b))
    "and" => Ok(a.bit_and(b))
    "or" => Ok(a.bit_or(b))
    "clear" => Ok(a.clear_bits(b))
    "andw" => Ok(a.word_and(b))
    "xorw" => Ok(a.word_xor(b))
    else => Err(.BadOp(op))
  }
}
let r = compute(args[0], args[1] as Int, args[2] as Int)?
print (f"{r}")
