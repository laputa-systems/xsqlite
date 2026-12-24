type Case = {op: Str, a: Str, b: Str, code: Str}
type Sums = {s0: Int, s1: Int}

let max = 9223372036854775807
let min = -9223372036854775807 - 1
assert min == -9223372036854775807 - 1, "i64 minimum expression"
assert max == 9223372036854775807, "i64 maximum literal"
assert max - 1 == 9223372036854775806, "in-range subtraction"
assert min + 1 == -9223372036854775807, "in-range addition"
assert 3037000499 * 3037000499 == 9223372030926249001, "in-range multiplication"
assert -5 == 0 - 5, "negation of small value"

let exe = applet.current_exe()?
let child = process.script_path()?.parent() / "helpers" / "int_child.xsh"
let cases: List[Case] = [
  Case(op: "add", a: "9223372036854775807", b: "1", code: "integer-overflow"),
  Case(op: "sub", a: "-9223372036854775808", b: "1", code: "integer-overflow"),
  Case(op: "mul", a: "4611686018427387904", b: "2", code: "integer-overflow"),
  Case(op: "mul", a: "4294967295", b: "4294967295", code: "integer-overflow"),
  Case(op: "neg", a: "-9223372036854775808", b: "0", code: "integer-overflow"),
  Case(op: "div", a: "-9223372036854775808", b: "-1", code: "integer-overflow"),
  Case(op: "rem", a: "-9223372036854775808", b: "-1", code: "integer-overflow"),
  Case(op: "div", a: "1", b: "0", code: "division-by-zero"),
  Case(op: "rem", a: "1", b: "0", code: "division-by-zero"),
  Case(op: "shl", a: "1", b: "64", code: "integer-bitset"),
  Case(op: "shr", a: "1", b: "-1", code: "integer-bitset"),
  Case(op: "and", a: "1", b: "-1", code: "integer-bitset"),
  Case(op: "or", a: "-1", b: "1", code: "integer-bitset"),
  Case(op: "clear", a: "1", b: "-1", code: "integer-bitset"),
]
for c in cases {
  let out = run.capture --text $exe $child $c.op $c.a $c.b
  let code = out.status.exit_code() ?? -99
  assert code == 3, f"{c.op} {c.a} {c.b} exits 3, got {code}"
  assert out.stderr.find(c.code) != null, f"{c.op} {c.a} {c.b} reports {c.code}"
}

assert -7 / 2 == -3, "negative division truncates toward zero"
assert 7 / -2 == -3, "division sign truncates toward zero"
assert -7 / -2 == 3, "double-negative division"
assert -7 % 2 == -1, "remainder sign follows dividend"
assert 7 % -2 == 1, "remainder positive with negative divisor"
assert -7 % -2 == -1, "remainder double-negative"
assert 7 % 2 == 1, "positive remainder"
assert -6 % 2 == 0, "exact negative remainder"

assert 1.word_shl(63) == min, "word_shl sets sign bit"
assert 1.word_shl(62) == 4611686018427387904, "word_shl high bit"
assert (-1).word_shl(1) == -2, "word_shl discards high bit"
assert (-1).word_shr(1) == max, "word_shr zero-fills"
assert (-1).word_sar(1) == -1, "word_sar sign-extends"
assert min.word_shr(63) == 1, "word_shr high bit to low bit"
assert min.word_sar(63) == -1, "word_sar all ones"
assert 5.word_and(3) == 1, "word_and"
assert 5.word_or(2) == 7, "word_or"
assert 5.word_xor(1) == 4, "word_xor"
assert 4294967295.word_and(4294967295) == 4294967295, "word_and mask u32"
assert 4294967295.word_xor(4294967295) == 0, "word_xor u32 self"
assert 12.bit_and(10) == 8, "bit_and"
assert 12.bit_or(3) == 15, "bit_or"
assert 12.clear_bits(4) == 8, "clear_bits"
assert 4294967295.bit_and(4294967295) == 4294967295, "bit_and u32 mask"

pure add32(a: Int, b: Int) -> Int {
  (a + b).word_and(4294967295)
}
pure mul32(a: Int, b: Int) -> Int {
  let alo = a.word_and(65535)
  let ahi = a.word_shr(16).word_and(65535)
  let blo = b.word_and(65535)
  let bhi = b.word_shr(16).word_and(65535)
  let lo = alo * blo
  let mid = (ahi * blo + alo * bhi).word_and(65535)
  (lo + mid.word_shl(16)).word_and(4294967295)
}
pure wal_step(s0: Int, s1: Int, x: Int, y: Int) -> Sums {
  let n0 = (s0 + x + s1).word_and(4294967295)
  let n1 = (s1 + y + n0).word_and(4294967295)
  {s0: n0, s1: n1}
}
pure wal_checksum(words: List[Int]) -> Sums {
  var s0 = 0
  var s1 = 0
  var i = 0
  while i < words.len() {
    let r = wal_step(s0, s1, words[i], words[i + 1])
    s0 = r.s0
    s1 = r.s1
    i += 2
  }
  {s0: s0, s1: s1}
}

assert add32(4294967295, 1) == 0, "u32 add wraps to zero"
assert add32(4294967295, 4294967295) == 4294967294, "u32 add wraps to max-1"
assert add32(0, 4294967295) == 4294967295, "u32 add identity"
assert mul32(4294967295, 4294967295) == 1, "u32 multiply wraps"
assert mul32(2147483648, 2) == 0, "u32 multiply high bit wraps"
assert mul32(123456789, 987654321) == 4227814277, "u32 multiply known product"
assert add32(0, 1) == 1, "u32 add small"

let small = wal_checksum([1, 2, 3, 4])
assert small.s0 == 7 and small.s1 == 14, "WAL checksum small vector"
let saturated = wal_checksum([4294967295, 4294967295, 4294967295, 4294967295])
assert saturated.s0 == 4294967292, "WAL checksum u32 wrap s0"
assert saturated.s1 == 4294967289, "WAL checksum u32 wrap s1"

let words = bytes.from_ints([18, 52, 86, 120, 154, 188, 222, 240])?
let w0 = bytes.unpack_be(words, width: 4, offset: 0)?
let w1 = bytes.unpack_be(words, width: 4, offset: 4)?
assert w0 == 305419896 and w1 == 2596069104, "u32 big-endian words for checksum"

print "int_probe: checked overflow, shifts, masks, u32 wrapping checksum, division signs"
