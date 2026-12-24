let vals = [i for i in range(256)]
let all = bytes.from_ints(vals)?
assert all.len() == 256, "all 256 byte values encode"
for i in range(256) {
  assert (all.byte_at(i) ?? -1) == i, f"byte {i} roundtrip"
}
assert all.byte_at(-1) == null, "negative byte_at is null"
assert all.byte_at(256) == null, "past-end byte_at is null"
assert bytes.from_ints([-1]) is Err(_), "negative byte value rejected"
assert bytes.from_ints([256]) is Err(_), "byte value 256 rejected"
assert bytes.from_ints([300]) is Err(_), "byte value 300 rejected"

let nul = bytes.from_ints([97, 0, 98])?
assert nul.hex() == "610062", "embedded NUL preserved in Bytes"
assert nul.len() == 3, "embedded NUL counts as a byte"
let nul_text = nul.utf8()?
assert nul_text.byte_len() == 3, "embedded NUL valid UTF-8 text"
assert nul_text.count_chars() == 3, "embedded NUL counts as a char"
assert bytes.from_text(nul_text).hex() == "610062", "text/Bytes roundtrip with NUL"
assert bytes.from_text("a\0b").hex() == "610062", "literal NUL in Str"

let utf = bytes.from_text("é🦀")
assert utf.hex() == "c3a9f09fa680", "multibyte UTF-8 from_text"
assert utf.len() == 6, "multibyte UTF-8 byte length"
let utf_text = utf.utf8()?
assert utf_text.count_chars() == 2, "multibyte UTF-8 char count"
assert bytes.from_text(utf_text).hex() == utf.hex(), "multibyte text roundtrip"

let bad = bytes.from_ints([65, 255, 66])?
assert bad.hex() == "41ff42", "invalid UTF-8 bytes kept exact"
assert bad.utf8() is Err(_), "utf8 rejects invalid UTF-8"
let lossy = bytes.from_text(bad.decode_lossy())
assert lossy.hex() == "41efbfbd42", "decode_lossy uses U+FFFD"
let truncated = bytes.from_ints([226, 130])?
let truncated_lossy = bytes.from_text(truncated.decode_lossy())
assert truncated_lossy.hex() == "efbfbd", "truncated UTF-8 yields one replacement"
let existing_replacement = bytes.from_ints([239, 191, 189, 0])?
let existing_lossy = bytes.from_text(existing_replacement.decode_lossy())
assert existing_lossy.hex() == "efbfbd00", "existing U+FFFD and NUL preserved"

let u16be = bytes.pack_be(4660, 2)?
assert u16be.hex() == "1234", "u16 big-endian encode"
assert bytes.unpack_be(u16be, width: 2)? == 4660, "u16 big-endian decode"
let u16le = bytes.pack_le(4660, 2)?
assert u16le.hex() == "3412", "u16 little-endian encode"
assert bytes.unpack_le(u16le, width: 2)? == 4660, "u16 little-endian decode"
assert bytes.pack_be(65535, 2)?.hex() == "ffff", "u16 maximum encode"
assert bytes.unpack_be(bytes.from_ints([255, 255])?, width: 2)? == 65535, "u16 maximum decode"
assert bytes.pack_be(65536, 2) is Err(_), "u16 overflow rejected"
assert bytes.pack_be(-1, 2) is Err(_), "pack_be rejects negative"
assert bytes.pack_be(1, 3) is Err(_), "pack_be rejects width 3"

let u32be = bytes.pack_be(305419896, 4)?
assert u32be.hex() == "12345678", "u32 big-endian encode"
assert bytes.unpack_be(u32be, width: 4)? == 305419896, "u32 big-endian decode"
let u32le = bytes.pack_le(305419896, 4)?
assert u32le.hex() == "78563412", "u32 little-endian encode"
assert bytes.unpack_le(u32le, width: 4)? == 305419896, "u32 little-endian decode"
assert bytes.pack_be(4294967295, 4)?.hex() == "ffffffff", "u32 maximum encode"
assert bytes.unpack_be(bytes.from_ints([255, 255, 255, 255])?, width: 4)? == 4294967295, "u32 maximum decode"
assert bytes.pack_be(4294967296, 4) is Err(_), "u32 overflow rejected"

let u24_bytes = bytes.pack_be(1193046, 4)?.slice(1)
assert u24_bytes.hex() == "123456", "u24 via 4-byte pack plus slice"
let u24_padded = bytes.concat([bytes.from_ints([0])?, u24_bytes])
assert u24_padded.len() == 4, "u24 padded length"
assert bytes.unpack_be(u24_padded, width: 4)? == 1193046, "u24 decode via zero-padded u32"
let u24_max_bytes = bytes.pack_be(16777215, 4)?.slice(1)
assert u24_max_bytes.hex() == "ffffff", "u24 maximum encode"
let u24_max_padded = bytes.concat([bytes.from_ints([0])?, u24_max_bytes])
assert bytes.unpack_be(u24_max_padded, width: 4)? == 16777215, "u24 maximum decode"

let u48_bytes = bytes.pack_be(20015998343868, 8)?.slice(2)
assert u48_bytes.hex() == "123456789abc", "u48 via 8-byte pack plus slice"
let u48_padded = bytes.concat([bytes.from_ints([0, 0])?, u48_bytes])
assert u48_padded.len() == 8, "u48 padded length"
assert bytes.unpack_be(u48_padded, width: 8)? == 20015998343868, "u48 decode via zero-padded u64"
let u48_max_bytes = bytes.pack_be(281474976710655, 8)?.slice(2)
assert u48_max_bytes.hex() == "ffffffffffff", "u48 maximum encode"
let u48_max_padded = bytes.concat([bytes.from_ints([0, 0])?, u48_max_bytes])
assert bytes.unpack_be(u48_max_padded, width: 8)? == 281474976710655, "u48 maximum decode"
let u48_padded_offset = bytes.concat([bytes.from_ints([0, 0, 18, 52, 86, 120, 154, 188])?])
assert bytes.unpack_be(u48_padded_offset, width: 8, offset: 0)? == 20015998343868, "u48 padded decode at offset 0"
let unaligned = bytes.from_ints([0, 18, 52])?
assert bytes.unpack_be(unaligned, width: 2, offset: 1)? == 4660, "unaligned u16 decode at offset 1"
let unaligned_signed = bytes.from_ints([0, 255])?
assert bytes.unpack_signed(unaligned_signed, 1, 1, "big")? == -1, "unaligned signed decode at offset 1"

assert bytes.pack_signed(-1, 1, "big")?.hex() == "ff", "i8 -1 encode"
assert bytes.pack_signed(-128, 1, "big")?.hex() == "80", "i8 minimum encode"
assert bytes.pack_signed(127, 1, "big")?.hex() == "7f", "i8 maximum encode"
assert bytes.pack_signed(128, 1, "big") is Err(_), "i8 overflow rejected"
assert bytes.pack_signed(-129, 1, "big") is Err(_), "i8 underflow rejected"
assert bytes.pack_signed(-32768, 2, "big")?.hex() == "8000", "i16 minimum encode"
assert bytes.pack_signed(-2147483648, 4, "big")?.hex() == "80000000", "i32 minimum encode"
assert bytes.pack_signed(1, 3, "big") is Err(_), "pack_signed rejects width 3"
let i64min_be = bytes.pack_signed(-9223372036854775807 - 1, 8, "big")?
assert i64min_be.hex() == "8000000000000000", "i64 minimum big-endian encode"
assert bytes.unpack_signed(i64min_be, 0, 8, "big")? == -9223372036854775807 - 1, "i64 minimum signed decode"
assert bytes.unpack_be(i64min_be, width: 8)? == -9223372036854775807 - 1, "i64 minimum unpack_be signed decode"
let i64min_le = bytes.pack_signed(-9223372036854775807 - 1, 8, "little")?
assert i64min_le.hex() == "0000000000000080", "i64 minimum little-endian encode"
assert bytes.unpack_signed(i64min_le, 0, 8, "little")? == -9223372036854775807 - 1, "i64 minimum signed little decode"
let i64max_be = bytes.pack_signed(9223372036854775807, 8, "big")?
assert i64max_be.hex() == "7fffffffffffffff", "i64 maximum big-endian encode"
assert bytes.unpack_signed(i64max_be, 0, 8, "big")? == 9223372036854775807, "i64 maximum signed decode"
assert bytes.unpack_be(i64max_be, width: 8)? == 9223372036854775807, "i64 maximum unpack_be decode"
assert bytes.unpack_signed(bytes.from_ints([255])?, 0, 1, "big")? == -1, "i8 sign extension"
assert bytes.unpack_signed(bytes.from_ints([255, 255])?, 0, 2, "little")? == -1, "i16 little sign extension"

let f1 = bytes.pack_float(1.0, "binary64", "big")?
assert f1.hex() == "3ff0000000000000", "f64 1.0 big bits"
assert bytes.unpack_float(f1, 0, "binary64", "big")? == 1.0, "f64 1.0 decode"
assert bytes.pack_float(1.0, "binary64", "little")?.hex() == "000000000000f03f", "f64 1.0 little bits"
let fnegz = bytes.pack_float(-0.0, "binary64", "big")?
assert fnegz.hex() == "8000000000000000", "f64 -0.0 bits"
assert -0.0 == 0.0, "-0.0 equals 0.0"
let decoded_negz = bytes.unpack_float(fnegz, 0, "binary64", "big")?
assert bytes.pack_float(decoded_negz, "binary64", "big")?.hex() == "8000000000000000", "f64 -0.0 sign preserved through decode"
assert bytes.pack_float(-0.0, "binary64", "little")?.hex() == "0000000000000080", "f64 -0.0 little bits"
assert bytes.pack_float(-0.0, "binary32", "big")?.hex() == "80000000", "f32 -0.0 bits"
assert bytes.pack_float(-0.0, "binary16", "big")?.hex() == "8000", "f16 -0.0 bits"
assert bytes.pack_float(-0.0, "bfloat16", "big")?.hex() == "8000", "bf16 -0.0 bits"
assert bytes.pack_float(1.0, "binary32", "big")?.hex() == "3f800000", "f32 1.0 bits"
assert bytes.pack_float(1.0, "binary16", "big")?.hex() == "3c00", "f16 1.0 bits"
assert bytes.pack_float(1.0, "bfloat16", "big")?.hex() == "3f80", "bf16 1.0 bits"
let pos_inf = bytes.unpack_float(bytes.from_ints([127, 240, 0, 0, 0, 0, 0, 0])?, 0, "binary64", "big")?
assert bytes.pack_float(pos_inf, "binary64", "big")?.hex() == "7ff0000000000000", "f64 +infinity bits"
assert bytes.pack_float(pos_inf, "binary32", "big")?.hex() == "7f800000", "f32 +infinity bits"
assert bytes.pack_float(pos_inf, "binary16", "big")?.hex() == "7c00", "f16 +infinity bits"
assert bytes.pack_float(pos_inf, "bfloat16", "big")?.hex() == "7f80", "bf16 +infinity bits"
let neg_inf = bytes.unpack_float(bytes.from_ints([255, 240, 0, 0, 0, 0, 0, 0])?, 0, "binary64", "big")?
assert bytes.pack_float(neg_inf, "binary64", "big")?.hex() == "fff0000000000000", "f64 -infinity bits"
let nan = bytes.unpack_float(bytes.from_ints([255, 248, 0, 0, 0, 0, 0, 1])?, 0, "binary64", "big")?
assert nan != nan, "NaN is unequal to itself"
assert bytes.pack_float(nan, "binary64", "big")?.hex() == "7ff8000000000000", "f64 NaN canonicalized"
assert bytes.pack_float(nan, "binary32", "big")?.hex() == "7fc00000", "f32 NaN canonicalized"
assert bytes.pack_float(nan, "binary16", "big")?.hex() == "7e00", "f16 NaN canonicalized"
assert bytes.pack_float(nan, "bfloat16", "big")?.hex() == "7fc0", "bf16 NaN canonicalized"
let nan32 = bytes.unpack_float(bytes.from_ints([255, 192, 0, 1])?, 0, "binary32", "big")?
assert nan32 != nan32, "f32 NaN is unequal to itself"
assert bytes.pack_float(nan32, "binary32", "big")?.hex() == "7fc00000", "f32 NaN payload canonicalized"

let four = bytes.from_ints([1, 2, 3, 4])?
assert four.slice(1, 2).hex() == "0203", "Bytes.slice offset and length"
assert four.slice(2).hex() == "0304", "Bytes.slice to end"
assert four[1..3].hex() == "0203", "Bytes bracket slice half-open"
assert four.slice(4, 0).hex() == "", "Bytes.slice empty at end"
assert bytes.concat([bytes.from_ints([1, 2])?, bytes.from_ints([3])?]).hex() == "010203", "bytes.concat"
assert bytes.zero(3)?.hex() == "000000", "bytes.zero"
assert four.find(bytes.from_ints([2, 3])?) == 1, "Bytes.find"
assert four.find(bytes.from_ints([9])?) == null, "Bytes.find miss"
assert four.compare(four).equal, "Bytes.compare equal"
assert bytes.from_ints([1])?.compare(bytes.from_ints([2])?).left == 1, "Bytes.compare order"

print "bytes_probe: 256 values, NUL, u16/u24/u32/u48/i64, float bit patterns, UTF-8 boundaries"
