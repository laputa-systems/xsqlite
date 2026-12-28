##! Reference tests for record_fast.decode_row_mapped: fused record decode plus rowid and REAL-affinity mapping compared against record_fast.decode and the row mapping rules, covering short records, 3/6-byte integer bodies, constant serial types 8/9 in REAL columns, stored NaN, rowid alias overrides, WITHOUT ROWID output, selective needed-column placeholders and corrupt record error parity with decode.

use src.contracts.failure
use src.contracts.value
use src.storage.codec.record
use src.storage.tree.record_fast

type Tally = {checks: Int, mismatches: Int, reported: Int}

pure show_value(item: value.Value) -> Str {
  match item {
    value.SqlNull => "n",
    value.SqlInt(integer) => f"i:{integer}",
    value.SqlReal(real_value) => "r:" + (bytes.pack_float(real_value, "binary64", "big") ?? b"").hex(),
    value.SqlText(data) => "t:" + data.hex(),
    value.SqlBlob(data) => "b:" + data.hex(),
  }
}

pure show_row(row: List[value.Value]) -> Str {
  var parts: List[Str] = []
  for item in row { parts += [show_value(item)] }
  parts.join("|")
}

pure rows_equal(left: List[value.Value], right: List[value.Value]) -> Bool {
  if left.len() != right.len() { return false }
  var index = 0
  while index < left.len() {
    if show_value(left[index]) != show_value(right[index]) { return false }
    index += 1
  }
  true
}

pure error_text(result: Result[Unit, failure.DbError]) -> Str {
  match result {
    Ok(_) => "ok",
    Err(error) => match error {
      failure.DbError.Corrupt {page, message} => f"corrupt:{page}:{message}",
      else => "other",
    },
  }
}

proc check_error(tally_in: Tally, label: Str, data: Bytes, alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int) -> Tally {
  var tally = tally_in
  tally.checks += 1
  let reference = match record_fast.decode(data) {
    Ok(_) => "ok",
    Err(error) => match error {
      failure.DbError.Corrupt {page, message} => f"corrupt:{page}:{message}",
      else => "other",
    },
  }
  let actual = match record_fast.decode_row_mapped(data, alias, real_flags, needed_flags, width, 7, true) {
    Ok(_) => "ok",
    Err(error) => match error {
      failure.DbError.Corrupt {page, message} => f"corrupt:{page}:{message}",
      else => "other",
    },
  }
  if reference != actual {
    tally.mismatches += 1
    if tally.reported < 20 {
      tally.reported += 1
      print f"ERROR MISMATCH {label}: decode={reference} mapped={actual}"
    }
  }
  tally
}

proc check_error_selected(tally_in: Tally, label: Str, data: Bytes, alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int) -> Tally {
  var tally = tally_in
  tally.checks += 1
  let reference = match record_fast.decode(data) {
    Ok(_) => "ok",
    Err(error) => match error {
      failure.DbError.Corrupt {page, message} => f"corrupt:{page}:{message}",
      else => "other",
    },
  }
  let actual = match record_fast.decode_row_selected(data, alias, real_flags, needed_flags, width, 7, true, true) {
    Ok(_) => "ok",
    Err(error) => match error {
      failure.DbError.Corrupt {page, message} => f"corrupt:{page}:{message}",
      else => "other",
    },
  }
  if reference != actual {
    tally.mismatches += 1
    if tally.reported < 20 {
      tally.reported += 1
      print f"SELECTED ERROR MISMATCH {label}: decode={reference} selected={actual}"
    }
  }
  tally
}

pure expected_mapping(values: List[value.Value], alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int, rowid: Int, include_rowid: Bool) -> List[value.Value] {
  if values.len() < width { return [] }
  var out: List[value.Value] = []
  var index = 0
  while index < width {
    if !needed_flags[index] {
      out += [value.SqlNull]
    } else if index == alias {
      out += [value.SqlInt(rowid)]
    } else {
      let raw = values[index]
      var mapped = raw
      if real_flags[index] {
        match raw {
          value.SqlInt(integer) => { mapped = value.SqlReal(integer.float()) },
          else => {},
        }
      }
      out += [mapped]
    }
    index += 1
  }
  if include_rowid { out += [value.SqlInt(rowid)] }
  out
}

proc check_mapping(tally_in: Tally, label: Str, data: Bytes, values: List[value.Value], alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int, rowid: Int, include_rowid: Bool) -> Result[Tally] {
  var tally = tally_in
  tally.checks += 1
  let expected = expected_mapping(values, alias, real_flags, needed_flags, width, rowid, include_rowid)
  let actual = record_fast.decode_row_mapped(data, alias, real_flags, needed_flags, width, rowid, include_rowid)?
  if !rows_equal(actual, expected) {
    tally.mismatches += 1
    if tally.reported < 20 {
      tally.reported += 1
      print f"MISMATCH {label}: expected={show_row(expected)} actual={show_row(actual)}"
    }
  }
  tally = check_selected(tally, label + " selected", data, values, alias, real_flags, needed_flags, width, rowid, include_rowid, include_rowid)?
  tally = check_selected(tally, label + " selected no-rowid", data, values, alias, real_flags, needed_flags, width, rowid, include_rowid, false)?
  Ok(tally)
}

pure expected_selected(values: List[value.Value], alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int, rowid: Int, include_rowid: Bool, want_rowid: Bool) -> List[value.Value] {
  if values.len() < width { return [] }
  var out: List[value.Value] = []
  var index = 0
  while index < width {
    if needed_flags[index] {
      if index == alias {
        out += [value.SqlInt(rowid)]
      } else {
        let raw = values[index]
        var mapped = raw
        if real_flags[index] {
          match raw {
            value.SqlInt(integer) => { mapped = value.SqlReal(integer.float()) },
            else => {},
          }
        }
        out += [mapped]
      }
    }
    index += 1
  }
  if want_rowid and include_rowid { out += [value.SqlInt(rowid)] }
  out
}

proc check_selected(tally_in: Tally, label: Str, data: Bytes, values: List[value.Value], alias: Int, real_flags: List[Bool], needed_flags: List[Bool], width: Int, rowid: Int, include_rowid: Bool, want_rowid: Bool) -> Tally {
  var tally = tally_in
  tally.checks += 1
  let expected = expected_selected(values, alias, real_flags, needed_flags, width, rowid, include_rowid, want_rowid)
  match record_fast.decode_row_selected(data, alias, real_flags, needed_flags, width, rowid, include_rowid, want_rowid) {
    Ok(decoded) => {
      let actual = decoded.values
      if decoded.short and expected.len() > 0 {
        tally.mismatches += 1
        if tally.reported < 20 {
          tally.reported += 1
          print f"MISMATCH {label}: unexpected short record"
        }
      } else if !rows_equal(actual, expected) {
        tally.mismatches += 1
        if tally.reported < 20 {
          tally.reported += 1
          print f"MISMATCH {label}: expected={show_row(expected)} actual={show_row(actual)}"
        }
      }
    },
    Err(_) => {
      tally.mismatches += 1
      if tally.reported < 20 {
        tally.reported += 1
        print f"MISMATCH {label}: unexpected error"
      }
    },
  }
  tally
}

pure range_flags(count: Int, from: Int) -> List[Bool] {
  var out: List[Bool] = []
  var index = 0
  while index < count {
    out += [index == from]
    index += 1
  }
  out
}

pure all_needed(count: Int) -> List[Bool] {
  var out: List[Bool] = []
  var index = 0
  while index < count {
    out += [true]
    index += 1
  }
  out
}

pure pow2(power: Int) -> Int {
  var value = 1
  var index = 0
  while index < power {
    value = value * 2
    index += 1
  }
  value
}

pure pattern_flags(count: Int, mask: Int) -> List[Bool] {
  var out: List[Bool] = []
  var index = 0
  while index < count {
    out += [(mask / pow2(index)) % 2 == 1]
    index += 1
  }
  out
}

proc main() {
  var tally = Tally(checks: 0, mismatches: 0, reported: 0)
  let value_sets: List[List[value.Value]] = [
    [],
    [value.SqlNull],
    [value.SqlInt(0)],
    [value.SqlInt(1)],
    [value.SqlInt(2)],
    [value.SqlInt(300)],
    [value.SqlInt(100000)],
    [value.SqlInt(-100000)],
    [value.SqlInt(2147483647)],
    [value.SqlInt(4000000000)],
    [value.SqlInt(-4000000000)],
    [value.SqlInt(9223372036854775807)],
    [value.SqlInt(-9223372036854775807)],
    [value.SqlReal(1.5), value.SqlInt(0), value.SqlInt(1), value.SqlReal(-0.0)],
    [value.SqlText(bytes.from_text("x")), value.SqlText(bytes.from_text("")), value.SqlBlob(bytes.from_ints([0, 255]) ?? b""), value.SqlNull],
    [value.SqlInt(0), value.SqlInt(1), value.SqlInt(2), value.SqlInt(300), value.SqlInt(100000), value.SqlInt(4000000000), value.SqlInt(9223372036854775807)]
  ]
  for values in value_sets {
    let encoded = record.encode(values)?
    var base_flags: List[Bool] = []
    var index = 0
    while index < values.len() {
      base_flags += [false]
      index += 1
    }
    var width_choice = 0
    while width_choice < 3 {
      let width = if width_choice == 0 { values.len() } else if width_choice == 1 { if values.len() > 0 { values.len() - 1 } else { 0 } } else { values.len() + 2 }
      var alias_index = -1
      while alias_index <= width {
        for real_pos in [-1] + (if width > 0 { [0, width - 1] } else { [] }) {
          let real_flags = if real_pos < 0 { base_flags } else { range_flags(width, real_pos) }
          var mask = 0
          let complete = pow2(width)
          while mask < complete {
            let needed = pattern_flags(width, mask)
            let label = f"values_len={values.len()} width={width} alias={alias_index} real={real_pos} mask={mask}"
            tally = check_mapping(tally, label, encoded, values, alias_index, real_flags, needed, width, 42, true)?
            tally = check_mapping(tally, label + " norowid", encoded, values, alias_index, real_flags, needed, width, -9, false)?
            mask += 1
            if width > 5 and mask >= 16 { break }
          }
        }
        alias_index += 1
      }
      width_choice += 1
    }
    tally = check_mapping(tally, f"all-needed len={values.len()}", encoded, values, -1, base_flags, all_needed(values.len()), values.len(), 1234, true)?
  }

  # Stored NaN is read as NULL, except that the rowid alias overrides it.
  let nan_record = bytes.from_ints([2, 7, 127, 248, 0, 0, 0, 0, 0, 0]) ?? b""
  let nan_flags: List[Bool] = [false]
  let nan_needed: List[Bool] = [true]
  tally = check_mapping(tally, "nan", nan_record, [value.SqlNull], -1, nan_flags, nan_needed, 1, 5, true)?
  tally = check_mapping(tally, "nan real", nan_record, [value.SqlNull], -1, [true], nan_needed, 1, 5, true)?
  tally = check_mapping(tally, "nan alias", nan_record, [value.SqlInt(5)], 0, nan_flags, nan_needed, 1, 5, true)?

  # Constant integer serial types 8 and 9 in a REAL column convert to REAL like any other integer.
  let constants8 = bytes.from_ints([2, 8]) ?? b""
  let constants9 = bytes.from_ints([2, 9]) ?? b""
  let pair89 = bytes.from_ints([3, 8, 9]) ?? b""
  tally = check_mapping(tally, "serial8 real", constants8, [value.SqlInt(0)], -1, [true], [true], 1, 5, true)?
  tally = check_mapping(tally, "serial9 real", constants9, [value.SqlInt(1)], -1, [true], [true], 1, 5, true)?
  tally = check_mapping(tally, "serial8 int", constants8, [value.SqlInt(0)], -1, [false], [true], 1, 5, true)?
  tally = check_mapping(tally, "serial9 int", constants9, [value.SqlInt(1)], -1, [false], [true], 1, 5, true)?
  tally = check_mapping(tally, "serial89 real pair", pair89, [value.SqlInt(0), value.SqlInt(1)], -1, [true, true], [true, true], 2, 5, true)?
  tally = check_mapping(tally, "serial8 real alias", constants8, [value.SqlInt(5)], 0, [true], [true], 1, 5, true)?

  # Corrupt records fail with the same Corrupt page and message as decode.
  let corrupt_cases: List[Bytes] = [
    b"",
    b"\x05",
    b"\x80",
    b"\x01\x0a",
    b"\x01\x0b",
    b"\x02\x07",
    b"\x02\x01",
    b"\x03\x01\x02",
    b"\x01\x00\xff",
    b"\x02\x00\x00\x00",
    b"\x02\x81\x00"
  ]
  for data in corrupt_cases {
    let always = [true]
    let rf = [false]
    tally = check_error(tally, f"corrupt len={data.len()}", data, -1, rf, always, 1)
    tally = check_error(tally, f"corrupt alias len={data.len()}", data, 0, rf, always, 1)
    tally = check_error_selected(tally, f"corrupt selected len={data.len()}", data, -1, rf, always, 1)
    tally = check_error_selected(tally, f"corrupt selected alias len={data.len()}", data, 0, rf, always, 1)
  }

  print f"record_fast checks={tally.checks} mismatches={tally.mismatches}"
  if tally.mismatches > 0 {
    print "RECORD FAST REFERENCE FAILED"
    exit 1
  }
  print "RECORD FAST REFERENCE PASSED"
  exit 0
}
