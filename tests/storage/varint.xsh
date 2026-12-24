use src.storage.codec.varint
use src.contracts.failure

type VarintVector = {value: Int, hex: Str}

test varint_hand_vectors { |_|
  let vectors: List[VarintVector] = [
    VarintVector(value: 0, hex: "00"),
    VarintVector(value: 1, hex: "01"),
    VarintVector(value: 127, hex: "7f"),
    VarintVector(value: 128, hex: "8100"),
    VarintVector(value: 300, hex: "822c"),
    VarintVector(value: 16383, hex: "ff7f"),
    VarintVector(value: 16384, hex: "818000"),
    VarintVector(value: 2097151, hex: "ffff7f"),
    VarintVector(value: 2097152, hex: "81808000"),
    VarintVector(value: 72057594037927935, hex: "ffffffffffffff7f"),
    VarintVector(value: 72057594037927936, hex: "80c080808080808000"),
    VarintVector(value: -1, hex: "ffffffffffffffffff"),
    VarintVector(value: 9223372036854775807, hex: "bfffffffffffffffff"),
    VarintVector(value: -9223372036854775807 - 1, hex: "c08080808080808000"),
  ]
  for vector in vectors {
    let encoded = varint.encode(vector.value)
    assert encoded.hex() == vector.hex, f"varint {vector.value} encoded as {encoded.hex()}"
    let decoded = varint.decode(encoded)?
    assert decoded.value == vector.value, f"varint {vector.value} decoded as {decoded.value}"
    assert decoded.next == encoded.len(), "varint decode consumes the whole encoding"
    for prefix in range(encoded.len()) {
      assert varint.decode(encoded[..prefix]) is Err(_), f"prefix {prefix} of varint {vector.value} must fail"
    }
  }
}

test varint_decode_at_offset { |_|
  let data = bytes.from_ints([170, 130, 44, 187])?
  let decoded = varint.decode_at(data, 1)?
  assert decoded.value == 300, "offset decode finds the varint"
  assert decoded.next == 3, "offset decode reports the next offset"
  assert varint.decode_at(data, 4) is Err(_), "offset at end fails"
  assert varint.decode_at(data, -1) is Err(_), "negative offset fails"
}

test varint_random_round_trips { |_|
  var state = 1
  for i in range(400) {
    state = next_state(state)
    let a = state % 65536
    state = next_state(state)
    let b = state % 65536
    state = next_state(state)
    let c = state % 65536
    state = next_state(state)
    let d = state % 65536
    let value = a.word_shl(48).word_or(b.word_shl(32)).word_or(c.word_shl(16)).word_or(d)
    let encoded = varint.encode(value)
    assert encoded.len() >= 1 and encoded.len() <= 9, "varint length is between one and nine bytes"
    let decoded = varint.decode(encoded)?
    assert decoded.value == value, f"generated varint {value} round trips"
    assert decoded.next == encoded.len(), "generated varint decode consumes its bytes"
    assert varint.decode(encoded[..encoded.len() - 1]) is Err(_), "generated varint prefix fails"
  }
}

pure next_state(state: Int) -> Int {
  (state * 1103515245 + 12345) % 2147483648
}
