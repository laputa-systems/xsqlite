use src.contracts.failure
use src.contracts.value
use src.storage.codec.record

type RecordVector = {values: List[value.Value], hex: Str}

test record_hand_vectors { |_|
  let vectors: List[RecordVector] = [
    RecordVector(values: [], hex: "01"),
    RecordVector(values: [value.SqlNull], hex: "0200"),
    RecordVector(values: [value.SqlInt(0)], hex: "0208"),
    RecordVector(values: [value.SqlInt(1)], hex: "0209"),
    RecordVector(values: [value.SqlInt(2)], hex: "020102"),
    RecordVector(values: [value.SqlInt(-1)], hex: "0201ff"),
    RecordVector(values: [value.SqlInt(127)], hex: "02017f"),
    RecordVector(values: [value.SqlInt(128)], hex: "02020080"),
    RecordVector(values: [value.SqlInt(-128)], hex: "020180"),
    RecordVector(values: [value.SqlInt(32767)], hex: "02027fff"),
    RecordVector(values: [value.SqlInt(-32768)], hex: "02028000"),
    RecordVector(values: [value.SqlInt(8388607)], hex: "02037fffff"),
    RecordVector(values: [value.SqlInt(8388608)], hex: "020400800000"),
    RecordVector(values: [value.SqlInt(2147483647)], hex: "02047fffffff"),
    RecordVector(values: [value.SqlInt(2147483648)], hex: "0205000080000000"),
    RecordVector(values: [value.SqlInt(140737488355327)], hex: "02057fffffffffff"),
    RecordVector(values: [value.SqlInt(140737488355328)], hex: "02060000800000000000"),
    RecordVector(values: [value.SqlInt(9223372036854775807)], hex: "02067fffffffffffffff"),
    RecordVector(values: [value.SqlInt(-9223372036854775807 - 1)], hex: "02068000000000000000"),
    RecordVector(values: [value.SqlReal(1.5)], hex: "02073ff8000000000000"),
    RecordVector(values: [value.SqlReal(0.0)], hex: "02070000000000000000"),
    RecordVector(values: [value.SqlReal(-0.0)], hex: "02078000000000000000"),
    RecordVector(values: [value.SqlText(bytes.from_text("hi"))], hex: "02116869"),
    RecordVector(values: [value.SqlText(bytes.from_text(""))], hex: "020d"),
    RecordVector(values: [value.SqlBlob(bytes.from_ints([0, 255])?)], hex: "021000ff"),
    RecordVector(values: [value.SqlBlob(bytes.from_text(""))], hex: "020c"),
    RecordVector(values: [
      value.SqlInt(1),
      value.SqlText(bytes.from_text("ab")),
      value.SqlBlob(bytes.from_ints([1, 2, 3])?),
      value.SqlNull,
    ], hex: "05091112006162010203"),
  ]
  for vector in vectors {
    let encoded = record.encode(vector.values)?
    assert encoded.hex() == vector.hex, f"record encoded as {encoded.hex()}, expected {vector.hex}"
    let decoded = record.decode(encoded)?
    assert decoded.len() == vector.values.len(), "decoded record has the same field count"
    for i in range(decoded.len()) {
      assert same_value(decoded[i], vector.values[i]), f"field {i} round trips"
    }
    for prefix in range(encoded.len()) {
      assert record.decode(encoded[..prefix]) is Err(_), f"record prefix {prefix} must fail"
    }
  }
}

test record_zero_length_and_float_extremes { |_|
  let positive_inf = bytes.unpack_float(bytes.from_ints([127, 240, 0, 0, 0, 0, 0, 0])?, offset: 0, format: "binary64", endian: "big")?
  let negative_inf = bytes.unpack_float(bytes.from_ints([255, 240, 0, 0, 0, 0, 0, 0])?, offset: 0, format: "binary64", endian: "big")?
  let subnormal = bytes.unpack_float(bytes.from_ints([0, 0, 0, 0, 0, 0, 0, 1])?, offset: 0, format: "binary64", endian: "big")?
  let values: List[value.Value] = [
    value.SqlReal(positive_inf),
    value.SqlReal(negative_inf),
    value.SqlReal(subnormal),
    value.SqlReal(-0.0),
    value.SqlReal(0.0),
    value.SqlText(bytes.from_text("")),
    value.SqlBlob(bytes.from_text("")),
  ]
  let encoded = record.encode(values)?
  let decoded = record.decode(encoded)?
  assert same_value(decoded[0], values[0]), "positive infinity bits round trip"
  assert same_value(decoded[1], values[1]), "negative infinity bits round trip"
  assert same_value(decoded[2], values[2]), "subnormal bits round trip"
  assert same_value(decoded[3], values[3]), "negative zero bits round trip"
  assert same_value(decoded[4], values[4]), "positive zero bits round trip"
  assert same_value(decoded[5], values[5]), "empty text stays distinct"
  assert same_value(decoded[6], values[6]), "empty blob stays distinct"
  assert !same_value(decoded[3], decoded[4]), "negative and positive zero remain distinct values"
}

test record_nan_is_null { |_|
  let stored = record.decode(bytes.from_ints([2, 7, 127, 248, 0, 0, 0, 0, 0, 0])?)?
  assert same_value(stored[0], value.SqlNull), "a stored NaN reads as NULL"
  let nan = bytes.unpack_float(bytes.from_ints([127, 248, 0, 0, 0, 0, 0, 0])?, offset: 0, format: "binary64", endian: "big")?
  assert record.encode([value.SqlReal(nan)])?.hex() == "0200", "NaN is written as NULL"
}

test record_rejects_bad_serial_and_bounds { |_|
  assert record.decode(bytes.from_text("")) is Err(_), "empty record fails"
  assert record.decode(bytes.from_ints([0])?) is Err(_), "zero header size fails"
  assert record.decode(bytes.from_ints([2, 10])?) is Err(_), "reserved serial type 10 fails"
  assert record.decode(bytes.from_ints([2, 11])?) is Err(_), "reserved serial type 11 fails"
  assert record.decode(bytes.from_ints([2, 2])?) is Err(_), "short integer body fails"
  assert record.decode(bytes.from_ints([2, 1, 0, 1])?) is Err(_), "trailing record bytes fail"
  assert record.decode(bytes.from_ints([3, 130, 0])?) is Err(_), "serial type exceeding body fails"
  let zero_blob = record.decode(bytes.from_ints([2, 12])?)?
  assert same_value(zero_blob[0], value.SqlBlob(bytes.from_text(""))), "serial 12 is empty blob"
  let zero_text = record.decode(bytes.from_ints([2, 13])?)?
  assert same_value(zero_text[0], value.SqlText(bytes.from_text(""))), "serial 13 is empty text"
}

test record_random_round_trips { |_|
  var state = 12345
  for sample in range(150) {
    state = next_state(state)
    let field_count = state % 9
    var values: List[value.Value] = []
    for j in range(field_count) {
      state = next_state(state)
      let choice = state % 5
      if choice == 0 {
        values += [value.SqlNull]
      } else if choice == 1 {
        state = next_state(state)
        let a = state % 65536
        state = next_state(state)
        let b = state % 65536
        state = next_state(state)
        let c = state % 65536
        state = next_state(state)
        let d = state % 65536
        let number = a.word_shl(48).word_or(b.word_shl(32)).word_or(c.word_shl(16)).word_or(d)
        values += [value.SqlInt(number)]
      } else if choice == 2 {
        state = next_state(state)
        let bits_high = state % 65536
        state = next_state(state)
        let bits_mid = state % 65536
        state = next_state(state)
        let bits_low = state % 65536
        let pattern = bits_high.word_shl(48).word_or(bits_mid.word_shl(32)).word_or(bits_low)
        let float_result = bytes.unpack_float(bits_of(pattern), offset: 0, format: "binary64", endian: "big")
        match float_result {
          Ok(number) => {
            if number == number {
              values += [value.SqlReal(number)]
            } else {
              values += [value.SqlReal(1.25)]
            }
          }
          Err(_) => { values += [value.SqlReal(-1.25)] }
        }
      } else if choice == 3 {
        state = next_state(state)
        let len = state % 13
        var octets: List[Int] = []
        for k in range(len) {
          state = next_state(state)
          octets += [state % 256]
        }
        values += [value.SqlText(bytes.from_ints(octets) ?? bytes.from_text(""))]
      } else {
        state = next_state(state)
        let len = state % 13
        var octets: List[Int] = []
        for k in range(len) {
          state = next_state(state)
          octets += [state % 256]
        }
        values += [value.SqlBlob(bytes.from_ints(octets) ?? bytes.from_text(""))]
      }
    }
    let encoded = record.encode(values)?
    let decoded = record.decode(encoded)?
    assert decoded.len() == values.len(), "generated record keeps its field count"
    for i in range(decoded.len()) {
      assert same_value(decoded[i], values[i]), f"generated field {i} of sample {sample} round trips"
    }
    for prefix in range(encoded.len()) {
      assert record.decode(encoded[..prefix]) is Err(_), f"generated record prefix {prefix} must fail"
    }
  }
}

test record_single_byte_corruptions { |_|
  let sample = record.encode([
    value.SqlInt(300),
    value.SqlText(bytes.from_text("abc")),
    value.SqlReal(1.5),
    value.SqlNull,
    value.SqlBlob(bytes.from_ints([7, 8])?),
  ])?
  let octets = [byte for byte in sample]
  for i in range(octets.len()) {
    for replacement in range(256) {
      var mutated: List[Int] = []
      for j in range(octets.len()) {
        if j == i {
          mutated += [replacement]
        } else {
          mutated += [octets[j]]
        }
      }
      let buffer = bytes.from_ints(mutated) ?? bytes.from_text("")
      let outcome = match record.decode(buffer) {
        Ok(decoded) => decoded.len()
        Err(_) => -1
      }
      assert outcome >= -1, "a corrupted record yields a value or a typed failure"
    }
  }
}

pure next_state(state: Int) -> Int {
  (state * 1103515245 + 12345) % 2147483648
}

pure bits_of(value: Int) -> Bytes {
  var out: List[Int] = []
  var shift = 56
  while shift >= 0 {
    out += [value.word_shr(shift).word_and(255)]
    shift -= 8
  }
  bytes.from_ints(out) ?? bytes.from_text("")
}

pure same_value(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => match right {
      value.SqlNull => true
      else => false
    }
    value.SqlInt(a) => match right {
      value.SqlInt(b) => a == b
      else => false
    }
    value.SqlReal(a) => match right {
      value.SqlReal(b) => real_bits_equal(a, b)
      else => false
    }
    value.SqlText(a) => match right {
      value.SqlText(b) => a == b
      else => false
    }
    value.SqlBlob(a) => match right {
      value.SqlBlob(b) => a == b
      else => false
    }
  }
}

pure real_bits_equal(left: Float, right: Float) -> Bool {
  match bytes.pack_float(left, "binary64", "big") {
    Ok(a) => match bytes.pack_float(right, "binary64", "big") {
      Ok(b) => a == b
      Err(_) => false
    }
    Err(_) => false
  }
}
