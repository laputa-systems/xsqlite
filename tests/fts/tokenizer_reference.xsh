use src.contracts.failure
use src.fts.tokenizer
use sqlite

type DbCell = Union[Int, Float, Str, Bytes]?
type DbParam = Union[Int, Float, Str, Bytes, Bool]?
type Counts = {name: Str, comparisons: Int, mismatches: Int}
type Draw = {value: Int, state: Int}
type RandomBytes = {data: Bytes, state: Int}
type TokenizerSpec = {label: Str, args: List[Str], sql_tokenize: Str, check_highlights: Bool}
type InvalidSpec = {label: Str, args: List[Str], sql_tokenize: Str}
type UnsupportedCase = {name: Str, feature: Str}

const LIMIT_CP = 196608
const INSERT_BATCH = 500
const REPORT_LIMIT = 20
const RANDOM_SEED = 987654321
const RANDOM_DOCS = 160

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state_in: Int, bound: Int) -> Draw {
  let state = next_random(state_in)
  Draw(value: state % bound, state: state)
}

pure cell_int(cell: DbCell) -> Int {
  let value: Any = cell
  if value is Int { return value }
  -1
}

pure cell_text(cell: DbCell) -> Str {
  let value: Any = cell
  if value is Str { return value }
  ""
}

pure sql_error(error_value: failure.DbError) -> Bool {
  match error_value {
    failure.DbError.Sql {..} => true
    else => false
  }
}

pure unsupported_error(error_value: failure.DbError, wanted_feature: Str) -> Bool {
  match error_value {
    failure.DbError.Unsupported {feature, message} => feature == wanted_feature and message != ""
    else => false
  }
}

proc utf8_bytes(cp: Int) -> Bytes {
  var out: List[Int] = []
  if cp < 128 {
    out = [cp]
  } else if cp < 2048 {
    out = [192 + cp.word_shr(6), 128 + cp.bit_and(63)]
  } else if cp < 65536 {
    out = [224 + cp.word_shr(12), 128 + (cp.word_shr(6)).bit_and(63), 128 + cp.bit_and(63)]
  } else {
    out = [240 + cp.word_shr(18), 128 + (cp.word_shr(12)).bit_and(63), 128 + (cp.word_shr(6)).bit_and(63), 128 + cp.bit_and(63)]
  }
  bytes.from_ints(out) ?? b""
}

proc raw_bytes(codes: List[Int]) -> Bytes {
  bytes.from_ints(codes) ?? b""
}

pure doc_codepoints(cps: List[Int]) -> Bytes {
  var out: List[Int] = []
  for cp in cps {
    var encoded: List[Int] = []
    if cp < 128 {
      encoded = [cp]
    } else if cp < 2048 {
      encoded = [192 + cp.word_shr(6), 128 + cp.bit_and(63)]
    } else if cp < 65536 {
      encoded = [224 + cp.word_shr(12), 128 + (cp.word_shr(6)).bit_and(63), 128 + cp.bit_and(63)]
    } else {
      encoded = [240 + cp.word_shr(18), 128 + (cp.word_shr(12)).bit_and(63), 128 + (cp.word_shr(6)).bit_and(63), 128 + cp.bit_and(63)]
    }
    var i = 0
    while i < encoded.len() {
      out += [encoded[i]]
      i += 1
    }
  }
  bytes.from_ints(out) ?? b""
}

pure append_bytes(out_input: List[Int], data: Bytes) -> List[Int] {
  var out = out_input
  var i = 0
  while i < data.len() {
    out += [data.byte_at(i) ?? 0]
    i += 1
  }
  out
}

proc build_atoms() -> List[Bytes] {
  var atoms: List[Bytes] = []
  var byte_value = 0
  while byte_value < 256 {
    atoms += [raw_bytes([byte_value])]
    byte_value += 1
  }
  let sample_points: List[Int] = [
    160, 173, 178, 181, 187, 192, 214, 216, 223, 224, 233, 241, 247, 255,
    256, 304, 305, 376, 383, 400, 453, 465, 469, 470, 471, 473, 478, 500,
    537, 688, 700, 710, 837, 880, 902, 913, 931, 940, 961, 962, 975, 976,
    983, 1008, 1024, 1030, 1040, 1072, 1120, 1162, 1216, 1232, 1329, 1369,
    1423, 1488, 1547, 1600, 1632, 1748, 1765, 1807, 1900, 1994, 2027, 2048,
    2074, 2208, 2304, 2307, 2362, 2406, 2433, 2494, 2561, 2685, 2816, 2880,
    3000, 3072, 3328, 3584, 3840, 4096, 4256, 4304, 4352, 4448, 4608, 4816,
    5024, 5120, 5376, 5620, 5712, 5792, 5870, 5888, 5984, 6016, 6112, 6144,
    6160, 8192, 8211, 8226, 8232, 8233, 8250, 8304, 8448, 8486, 8531, 8544,
    8579, 8592, 9312, 9398, 9472, 9600, 9728, 9984, 10176, 10240, 10624,
    10752, 11008, 11264, 11360, 11373, 11499, 11506, 11904, 12288, 12352,
    12448, 12800, 13312, 19968, 20013, 40908, 44032, 44033, 55203, 55296,
    57343, 57344, 57345, 63743, 63744, 64256, 65024, 65281, 65313, 65345,
    65504, 65533, 66560, 66561, 66599, 66600, 119808, 128512, 131072,
    194560, 196608, 196607,
  ]
  for cp in sample_points {
    atoms += [doc_codepoints([cp])]
  }
  var mark = 768
  while mark < 818 {
    atoms += [doc_codepoints([mark])]
    mark += 1
  }
  let raw_atoms: List[List[Int]] = [
    [128], [191], [192, 128], [192, 191], [194], [195, 65], [197, 65],
    [224, 128], [224, 130, 172], [226, 130], [237, 160, 128],
    [240, 159, 152, 128], [244, 144, 128, 128], [244, 191, 191, 191],
    [245, 128, 128, 128], [248, 128, 128, 128, 128], [254], [255],
    [226, 130, 172, 128, 128], [240, 159, 152, 128, 128],
  ]
  for codes in raw_atoms {
    atoms += [raw_bytes(codes)]
  }
  atoms
}

proc build_fixed_docs() -> List[Bytes] {
  var docs: List[Bytes] = []
  docs += [doc_codepoints([])]
  docs += [doc_codepoints([97])]
  docs += [doc_codepoints([65, 90, 97, 122, 48, 57])]
  docs += [doc_codepoints([67, 97, 102, 233, 32, 102, 111, 111, 95, 98, 97, 114, 32, 49, 50, 51])]
  docs += [doc_codepoints([233, 233, 201, 32, 241, 209, 252, 220])]
  docs += [doc_codepoints([101, 769, 101, 768, 101, 776, 101, 787, 97, 769])]
  docs += [doc_codepoints([769, 97, 32, 769, 32, 98])]
  docs += [doc_codepoints([469, 470, 471, 472, 473, 474, 475, 476, 478, 479, 500, 501])]
  docs += [doc_codepoints([256, 257, 304, 305, 376, 377, 383, 400, 453, 454])]
  docs += [doc_codepoints([769, 770, 771, 772, 773, 774, 775, 776, 777, 778, 779, 780, 781, 782, 783, 784, 785, 786, 787, 788, 789, 790, 791, 792, 793, 794, 795, 796, 797, 798, 799, 800, 801, 802, 803, 804, 805, 806, 807, 808, 809, 810, 811, 812, 813, 814, 815, 816, 817])]
  docs += [doc_codepoints([20013, 25991, 26085, 26412, 35486, 54620, 44397, 50612])]
  docs += [doc_codepoints([57344, 888, 12256, 57345, 63743, 65533])]
  docs += [doc_codepoints([128512, 128512, 32, 128512, 128512])]
  docs += [doc_codepoints([66560, 66561, 66599, 66600, 66601, 66639])]
  docs += [doc_codepoints([65, 95, 45, 46, 58, 47, 59, 92, 43, 61, 42, 38, 94, 36, 35, 64, 33, 63, 44, 39, 40, 41])]
  docs += [doc_codepoints([32, 9, 10, 13, 11, 12, 0, 32, 65, 32, 66, 0, 67])]
  docs += [doc_codepoints([687, 688, 689, 690, 691, 692, 693, 694, 695, 696, 697, 698, 699, 700, 701, 702])]
  docs += [doc_codepoints([65, 769, 65, 770, 65, 771, 65, 776, 65, 778, 65, 787, 65, 8364])]
  docs += [doc_codepoints([101, 769, 770, 771, 772, 773, 774, 775, 776, 777, 778, 779, 780, 781, 782, 783, 784, 785, 786, 787])]
  docs += [doc_codepoints([102, 105, 32, 102, 105, 32, 102, 105, 32, 102, 105])]
  docs += [raw_bytes([])]
  docs += [raw_bytes([128])]
  docs += [raw_bytes([191, 65])]
  docs += [raw_bytes([192, 128, 97, 98])]
  docs += [raw_bytes([195])]
  docs += [raw_bytes([197, 65, 66])]
  docs += [raw_bytes([224, 130, 172, 65])]
  docs += [raw_bytes([226, 130, 172, 128, 128, 65])]
  docs += [raw_bytes([237, 160, 128, 65])]
  docs += [raw_bytes([237, 191, 191, 65])]
  docs += [raw_bytes([240, 159, 152, 128, 65])]
  docs += [raw_bytes([244, 144, 128, 128, 65])]
  docs += [raw_bytes([245, 128, 128, 128, 65])]
  docs += [raw_bytes([248, 128, 128, 128, 128, 65])]
  docs += [raw_bytes([254, 65, 255, 66])]
  docs += [raw_bytes([97, 0, 98, 32, 99])]
  docs += [raw_bytes([192, 128, 32, 194, 128, 32, 195, 129, 32, 226, 130, 172])]
  docs += [raw_bytes([226, 130] + [128 + 1 for i in range(40)])]
  docs += [raw_bytes([240, 159] + [128 + 2 for i in range(30)])]
  docs += [doc_codepoints([65 for i in range(300)])]
  docs += [doc_codepoints([97, 768, 769, 770, 771, 772, 773, 774, 775, 776, 777, 778, 779, 780, 781, 782, 783, 784, 785, 786, 787, 788, 789, 790, 791, 792, 793, 794, 795, 796, 797, 798, 799, 800, 801, 802, 803, 804, 805, 806, 807, 808, 809, 810, 811, 812, 813, 814, 815, 816, 817])]
  docs += [raw_bytes([i for i in range(256)])]
  docs += [doc_codepoints([255 - i for i in range(128)])]
  docs
}

pure random_doc(state_in: Int, atoms: List[Bytes]) -> RandomBytes {
  let length_draw = draw_below(state_in, 16)
  var state = length_draw.state
  var out: List[Int] = []
  var i = 0
  while i < length_draw.value {
    let picked = draw_below(state, atoms.len())
    state = picked.state
    out = append_bytes(out, atoms[picked.value])
    i += 1
  }
  RandomBytes(data: bytes.from_ints(out) ?? b"", state: state)
}

proc build_documents() -> List[Bytes] {
  let atoms = build_atoms()
  var docs = build_fixed_docs()
  var state = RANDOM_SEED
  var generated = 0
  while generated < RANDOM_DOCS {
    let created = random_doc(state, atoms)
    state = created.state
    docs += [created.data]
    generated += 1
  }
  docs
}

proc category_probe_docs() -> List[Bytes] {
  let reps: List[Int] = [
    0, 173, 55296, 97, 688, 170, 453, 65, 2307, 1160, 768, 48, 5870, 178,
    95, 45, 41, 187, 171, 33, 40, 36, 94, 43, 166, 8232, 8233, 32, 57344,
    19969, 20013, 888, 12256, 128512, 66560, 469, 769, 913, 955,
  ]
  var docs: List[Bytes] = []
  for cp in reps {
    docs += [doc_codepoints([cp])]
  }
  docs += [doc_codepoints([65, 97, 48, 32, 95, 45, 33, 40, 41, 34, 39, 92, 44, 46, 58])]
  var joined: List[Int] = []
  var index = 0
  while index < reps.len() {
    joined += [reps[index]]
    joined += [0]
    index += 1
  }
  docs += [doc_codepoints(joined)]
  docs += [doc_codepoints([67, 65, 70, 233, 32, 70, 79, 79, 95, 66, 65, 82, 32, 32511, 25991, 95, 45])]
  docs += [doc_codepoints([101, 769, 101, 776, 469, 472, 65, 769, 97, 0, 66])]
  docs
}

pure same_term(actual: Bytes, oracle_hex: Str) -> Bool {
  actual.hex() == oracle_hex
}

pure has_zero(data: Bytes) -> Bool {
  var i = 0
  while i < data.len() {
    if (data.byte_at(i) ?? 0) == 0 { return true }
    i += 1
  }
  false
}

pure fts_query(tokens: List[tokenizer.Token]) -> Str {
  var parts: List[Str] = []
  for item in tokens {
    let term = item.text.decode_lossy()
    let doubled = term.replace("\"", with: "\"\"")
    let quoted = "\"" + doubled + "\""
    var seen = false
    for existing in parts {
      if existing == quoted { seen = true }
    }
    if !seen { parts += [quoted] }
  }
  parts.join(" OR ")
}

pure highlighted_bytes(data: Bytes, tokens: List[tokenizer.Token]) -> Bytes {
  var out: List[Int] = []
  var cursor = 0
  for item in tokens {
    var i = cursor
    while i < item.start {
      out += [data.byte_at(i) ?? 0]
      i += 1
    }
    out += [91]
    i = item.start
    while i < item.end {
      out += [data.byte_at(i) ?? 0]
      i += 1
    }
    out += [93]
    cursor = item.end
  }
  var i = cursor
  while i < data.len() {
    out += [data.byte_at(i) ?? 0]
    i += 1
  }
  bytes.from_ints(out) ?? b""
}

proc insert_documents(db: SqliteDb, docs: List[Bytes]) -> Result[Unit] {
  let total = docs.len()
  var start = 0
  while start < total {
    let end = if start + INSERT_BATCH < total { start + INSERT_BATCH } else { total }
    var placeholders: List[Str] = []
    var params: List[DbParam] = []
    var i = start
    while i < end {
      placeholders += ["(?, ?)"]
      params += [i + 1]
      params += [docs[i]]
      i += 1
    }
    let sql = "INSERT INTO f(rowid, x) VALUES " + placeholders.join(",")
    let _ = db.execute(sql, params: params)?
    start = end
  }
  Ok(())
}

proc compare_documents(tok: tokenizer.Tokenizer, sql_tokenize: Str, docs: List[Bytes], check_highlights: Bool, label: Str) -> Result[Counts] {
  let db = sqlite.memory()?
  let ddl = "CREATE VIRTUAL TABLE f USING fts5(x, tokenize=" + sql_tokenize + ")"
  let _ = db.execute(ddl)?
  let _ = db.execute("CREATE VIRTUAL TABLE vi USING fts5vocab(f, instance)")?
  insert_documents(db, docs)?
  let result = db.query("SELECT doc, lower(hex(term)), offset FROM vi ORDER BY doc, offset")?
  let rows = result.rows
  var comparisons = 0
  var mismatches = 0
  var reported = 0
  var row_index = 0
  var doc_index = 0
  while doc_index < docs.len() {
    let doc_id = doc_index + 1
    let data = docs[doc_index]
    let expected = tokenizer.tokenize(tok, data)
    var previous_end = 0
    for item in expected {
      comparisons += 1
      if item.start < previous_end or item.end <= item.start or item.end > data.len() {
        mismatches += 1
        if reported < REPORT_LIMIT {
          reported += 1
          print f"OFFSET MISMATCH {label} doc={doc_id} start={item.start} end={item.end} previous={previous_end} len={data.len()}"
        }
      }
      previous_end = item.end
    }
    var j = 0
    while row_index < rows.len() and cell_int(rows[row_index][0]) == doc_id {
      let term = cell_text(rows[row_index][1])
      let offset = cell_int(rows[row_index][2])
      comparisons += 1
      if j < expected.len() {
        if !same_term(expected[j].text, term) or offset != j {
          mismatches += 1
          if reported < REPORT_LIMIT {
            reported += 1
            print f"TERM MISMATCH {label} doc={doc_id} got={term}@{offset} expected={expected[j].text.hex()}@{j}"
          }
        }
      } else {
        mismatches += 1
        if reported < REPORT_LIMIT {
          reported += 1
          print f"EXTRA TERM {label} doc={doc_id} got={term}@{offset}"
        }
      }
      row_index += 1
      j += 1
    }
    if j != expected.len() {
      mismatches += 1
      if reported < REPORT_LIMIT {
        reported += 1
        print f"COUNT MISMATCH {label} doc={doc_id} oracle={j} expected={expected.len()}"
      }
    }
    comparisons += 1
    if check_highlights and expected.len() > 0 and !has_zero(data) {
      var highlight_tokens: List[tokenizer.Token] = []
      for item in expected {
        let decoded = item.text.decode_lossy()
        if bytes.from_text(decoded) == item.text {
          let retokenized = tokenizer.tokenize(tok, item.text)
          if retokenized.len() == 1 and retokenized[0].text == item.text and retokenized[0].start == 0 and retokenized[0].end == item.text.len() {
            highlight_tokens += [item]
          }
        }
      }
      if highlight_tokens.len() > 0 {
        let query = fts_query(highlight_tokens)
        var params: List[DbParam] = [doc_id, query]
        let highlighted = db.query("SELECT lower(hex(highlight(f, 0, '[', ']'))) FROM f WHERE rowid = ? AND f MATCH ?", params: params)?
        let wanted = highlighted_bytes(data, highlight_tokens).hex()
        comparisons += 1
        if highlighted.rows.len() != 1 {
          mismatches += 1
          if reported < REPORT_LIMIT {
            reported += 1
            print f"HIGHLIGHT ROW MISMATCH {label} doc={doc_id} rows={highlighted.rows.len()}"
          }
        } else if cell_text(highlighted.rows[0][0]) != wanted {
          mismatches += 1
          if reported < REPORT_LIMIT {
            reported += 1
            print f"HIGHLIGHT MISMATCH {label} doc={doc_id} got={cell_text(highlighted.rows[0][0])} expected={wanted}"
          }
        }
      }
    }
    doc_index += 1
  }
  if row_index != rows.len() {
    mismatches += 1
    if reported < REPORT_LIMIT {
      print f"LEFTOVER ROWS {label} remaining={rows.len() - row_index}"
    }
  }
  db.close()?
  Ok(Counts(name: label, comparisons: comparisons, mismatches: mismatches))
}

proc run_documents_spec(args: List[Str], sql_tokenize: Str, docs: List[Bytes], check_highlights: Bool, label: Str) -> Result[Counts] {
  match tokenizer.create("unicode61", args) {
    Ok(tok) => compare_documents(tok, sql_tokenize, docs, check_highlights, label)
    Err(_) => Ok(Counts(name: label, comparisons: 1, mismatches: 1))
  }
}

proc insert_codepoint_batch(db: SqliteDb, first_cp: Int, count: Int) -> Result[Unit] {
  var placeholders: List[Str] = []
  var params: List[DbParam] = []
  var i = 0
  while i < count {
    let cp = first_cp + i
    placeholders += ["(?, ?)"]
    params += [cp + 1]
    params += [doc_codepoints([cp])]
    i += 1
  }
  let sql = "INSERT INTO f(rowid, x) VALUES " + placeholders.join(",")
  let _ = db.execute(sql, params: params)?
  Ok(())
}

proc run_exhaustive_spec(args: List[Str], sql_tokenize: Str, label: Str) -> Result[Counts] {
  match tokenizer.create("unicode61", args) {
    Err(_) => Ok(Counts(name: label, comparisons: 1, mismatches: 1))
    Ok(tok) => {
      let db = sqlite.memory()?
      let ddl = "CREATE VIRTUAL TABLE f USING fts5(x, tokenize=" + sql_tokenize + ")"
      let _ = db.execute(ddl)?
      let _ = db.execute("CREATE VIRTUAL TABLE vi USING fts5vocab(f, instance)")?
      var built = 0
      while built < LIMIT_CP {
        let remaining = LIMIT_CP - built
        let count = if remaining < INSERT_BATCH { remaining } else { INSERT_BATCH }
        insert_codepoint_batch(db, built, count)?
        built += count
      }
      let result = db.query("SELECT doc, lower(hex(term)), offset FROM vi ORDER BY doc, offset")?
      let rows = result.rows
      var comparisons = 0
      var mismatches = 0
      var reported = 0
      var row_index = 0
      var doc = 1
      while doc <= LIMIT_CP {
        let cp = doc - 1
        let payload = utf8_bytes(cp)
        let expected = tokenizer.tokenize(tok, payload)
        var previous_end = 0
        for item in expected {
          comparisons += 1
          if item.start < previous_end or item.end <= item.start or item.end > payload.len() {
            mismatches += 1
            if reported < REPORT_LIMIT {
              reported += 1
              print f"OFFSET MISMATCH {label} cp={cp} start={item.start} end={item.end}"
            }
          }
          previous_end = item.end
        }
        var j = 0
        while row_index < rows.len() and cell_int(rows[row_index][0]) == doc {
          let term = cell_text(rows[row_index][1])
          let offset = cell_int(rows[row_index][2])
          comparisons += 1
          if j < expected.len() {
            if !same_term(expected[j].text, term) or offset != j {
              mismatches += 1
              if reported < REPORT_LIMIT {
                reported += 1
                print f"TERM MISMATCH {label} cp={cp} got={term}@{offset} expected={expected[j].text.hex()}@{j}"
              }
            }
          } else {
            mismatches += 1
            if reported < REPORT_LIMIT {
              reported += 1
              print f"EXTRA TERM {label} cp={cp} got={term}@{offset}"
            }
          }
          row_index += 1
          j += 1
        }
        if j != expected.len() {
          mismatches += 1
          if reported < REPORT_LIMIT {
            reported += 1
            print f"COUNT MISMATCH {label} cp={cp} oracle={j} expected={expected.len()}"
          }
        }
        comparisons += 1
        doc += 1
      }
      if row_index != rows.len() {
        mismatches += 1
        print f"LEFTOVER ROWS {label} remaining={rows.len() - row_index}"
      }
      db.close()?
      Ok(Counts(name: label, comparisons: comparisons, mismatches: mismatches))
    }
  }
}

proc run_category_matrix() -> Result[Counts] {
  let names: List[Str] = [
    "Cc", "Cf", "Cn", "Cs", "Co", "Ll", "Lm", "Lo", "Lt", "Lu", "LC", "Mc",
    "Me", "Mn", "Nd", "Nl", "No", "Pc", "Pd", "Pe", "Pf", "Pi", "Po", "Ps",
    "Sc", "Sk", "Sm", "So", "Zl", "Zp", "Zs", "C*", "L*", "M*", "N*", "P*",
    "S*", "Z*", "L*Q*", "  L* N*  ", "",
  ]
  let docs = category_probe_docs()
  var comparisons = 0
  var mismatches = 0
  for name in names {
    let args: List[Str] = ["categories", name]
    let sql_tokenize = "'unicode61 categories ''" + name + "'''"
    let counts = run_documents_spec(args, sql_tokenize, docs, false, "categories_" + name)?
    comparisons += counts.comparisons
    mismatches += counts.mismatches
  }
  Ok(Counts(name: "category_matrix", comparisons: comparisons, mismatches: mismatches))
}

proc sqlite_accepts(sql_tokenize: Str) -> Bool {
  match sqlite.memory() {
    Err(_) => false
    Ok(db) => {
      let ddl = "CREATE VIRTUAL TABLE f USING fts5(x, tokenize=" + sql_tokenize + ")"
      let outcome = match db.execute(ddl) {
        Ok(_) => true
        Err(_) => false
      }
      match db.close() {
        Ok(_) => outcome
        Err(_) => outcome
      }
    }
  }
}

proc check_invalid_options() -> Counts {
  let specs: List[InvalidSpec] = [
    InvalidSpec(label: "odd_remove_diacritics", args: ["remove_diacritics"], sql_tokenize: "'unicode61 remove_diacritics'"),
    InvalidSpec(label: "remove_diacritics_3", args: ["remove_diacritics", "3"], sql_tokenize: "'unicode61 remove_diacritics 3'"),
    InvalidSpec(label: "remove_diacritics_10", args: ["remove_diacritics", "10"], sql_tokenize: "'unicode61 remove_diacritics 10'"),
    InvalidSpec(label: "remove_diacritics_x", args: ["remove_diacritics", "x"], sql_tokenize: "'unicode61 remove_diacritics x'"),
    InvalidSpec(label: "unknown_option", args: ["bogus", "1"], sql_tokenize: "'unicode61 bogus 1'"),
    InvalidSpec(label: "categories_unknown", args: ["categories", "Q*"], sql_tokenize: "'unicode61 categories ''Q*'''"),
    InvalidSpec(label: "categories_short", args: ["categories", "L"], sql_tokenize: "'unicode61 categories ''L'''"),
    InvalidSpec(label: "categories_trailing_short", args: ["categories", "L* Q"], sql_tokenize: "'unicode61 categories ''L* Q'''"),
    InvalidSpec(label: "tokenchars_odd", args: ["tokenchars"], sql_tokenize: "'unicode61 tokenchars'"),
    InvalidSpec(label: "separators_odd", args: ["separators"], sql_tokenize: "'unicode61 separators'"),
  ]
  var comparisons = 0
  var mismatches = 0
  for spec in specs {
    comparisons += 2
    let ours = match tokenizer.create("unicode61", spec.args) {
      Err(error_value) => sql_error(error_value)
      Ok(_) => false
    }
    let theirs = sqlite_accepts(spec.sql_tokenize)
    if !ours or theirs {
      mismatches += 1
      print f"INVALID OPTION MISMATCH {spec.label}: native_error={ours} sqlite_accepts={theirs}"
    }
  }
  let unsupported: List[UnsupportedCase] = [
    {name: "ascii", feature: "fts5-tokenize-ascii"},
    {name: "porter", feature: "fts5-tokenize-porter"},
    {name: "trigram", feature: "fts5-tokenize-trigram"},
    {name: "nosuch", feature: "fts5-tokenize-nosuch"},
  ]
  for item in unsupported {
    comparisons += 1
    let matched = match tokenizer.create(item.name, []) {
      Err(error_value) => unsupported_error(error_value, item.feature)
      Ok(_) => false
    }
    if !matched {
      mismatches += 1
      print f"UNSUPPORTED TOKENIZER MISMATCH {item.name}"
    }
  }
  Counts(name: "invalid_options", comparisons: comparisons, mismatches: mismatches)
}

proc negative_control() -> Counts {
  let tok = match tokenizer.create("unicode61", []) {
    Ok(created) => created
    Err(_) => { return Counts(name: "negative_control", comparisons: 0, mismatches: 0) }
  }
  let data = doc_codepoints([67, 97, 102, 233])
  let tokens = tokenizer.tokenize(tok, data)
  let db = match sqlite.memory() {
    Err(_) => { return Counts(name: "negative_control", comparisons: 0, mismatches: 0) }
    Ok(opened) => opened
  }
  let _ = match db.execute("CREATE VIRTUAL TABLE f USING fts5(x)") {
    Ok(_) => 0
    Err(_) => 0
  }
  let _ = match db.execute("CREATE VIRTUAL TABLE vi USING fts5vocab(f, instance)") {
    Ok(_) => 0
    Err(_) => 0
  }
  let _ = match db.execute("INSERT INTO f(rowid, x) VALUES (1, ?)", params: [data]) {
    Ok(_) => 0
    Err(_) => 0
  }
  var oracle_hex = ""
  match db.query("SELECT lower(hex(term)) FROM vi ORDER BY offset") {
    Ok(result) => {
      if result.rows.len() > 0 { oracle_hex = cell_text(result.rows[0][0]) }
    }
    Err(_) => ()
  }
  var comparisons = 0
  var mismatches = 0
  if tokens.len() > 0 {
    comparisons += 1
    let deliberately_wrong = raw_bytes([99, 97, 102, 101, 33, 33])
    if !same_term(deliberately_wrong, oracle_hex) { mismatches += 1 }
  }
  let _ = match db.close() {
    Ok(_) => 0
    Err(_) => 0
  }
  Counts(name: "negative_control", comparisons: comparisons, mismatches: mismatches)
}

pure spec(label: Str, args: List[Str], sql_tokenize: Str, check_highlights: Bool) -> TokenizerSpec {
  TokenizerSpec(label: label, args: args, sql_tokenize: sql_tokenize, check_highlights: check_highlights)
}

proc main() {
  let version_db = sqlite.memory()?
  let version_rows = version_db.query("SELECT sqlite_version()")?
  var sqlite_version = ""
  for row in version_rows.rows { sqlite_version = cell_text(row[0]) }
  version_db.close()?
  print f"sqlite_version={sqlite_version}"
  if sqlite_version != "3.54.1" {
    print "TOKENIZER REFERENCE FAILED: SQLite 3.54.1 is the tokenizer oracle"
    exit 1
  }

  let exhaustive_specs: List[TokenizerSpec] = [
    spec("default", [], "'unicode61'", false),
    spec("remove_diacritics_0", ["remove_diacritics", "0"], "'unicode61 remove_diacritics 0'", false),
    spec("remove_diacritics_2", ["remove_diacritics", "2"], "'unicode61 remove_diacritics 2'", false),
    spec("options_combined", ["categories", "L* Co Pc Pd", "tokenchars", "·😀", "separators", "aA0中", "remove_diacritics", "2"], "'unicode61 categories ''L* Co Pc Pd'' tokenchars ''·😀'' separators ''aA0中'' remove_diacritics 2'", false),
  ]
  let documents = build_documents()
  let random_specs: List[TokenizerSpec] = [
    spec("default", [], "'unicode61'", true),
    spec("remove_diacritics_0", ["remove_diacritics", "0"], "'unicode61 remove_diacritics 0'", true),
    spec("remove_diacritics_1", ["remove_diacritics", "1"], "'unicode61 remove_diacritics 1'", true),
    spec("remove_diacritics_2", ["remove_diacritics", "2"], "'unicode61 remove_diacritics 2'", true),
    spec("case_insensitive", ["REMOVE_DIACRITICS", "0"], "'UNICODE61 REMOVE_DIACRITICS 0'", true),
    spec("tokenchars_ascii", ["tokenchars", "_-.:"], "'unicode61 tokenchars ''_-.:'''", true),
    spec("tokenchars_separators", ["tokenchars", "·😀", "separators", "aA0中"], "'unicode61 tokenchars ''·😀'' separators ''aA0中'''", true),
    spec("categories_common", ["categories", "L* N* Co Pc Pd"], "'unicode61 categories ''L* N* Co Pc Pd'''", true),
    spec("categories_rare", ["categories", "Z* P* S* M*"], "'unicode61 categories ''Z* P* S* M*'''", false),
    spec("options_combined", ["categories", "L* Co Pc Pd", "tokenchars", "·😀", "separators", "aA0中", "remove_diacritics", "2"], "'unicode61 categories ''L* Co Pc Pd'' tokenchars ''·😀'' separators ''aA0中'' remove_diacritics 2'", true),
    spec("tokenchars_diacritic", ["tokenchars", "́"], "'unicode61 tokenchars ''́'''", true),
  ]

  var totals = Counts(name: "total", comparisons: 0, mismatches: 0)
  for item in exhaustive_specs {
    let counts = run_exhaustive_spec(item.args, item.sql_tokenize, item.label)?
    print f"exhaustive {counts.name}: comparisons={counts.comparisons} mismatches={counts.mismatches}"
    totals.comparisons += counts.comparisons
    totals.mismatches += counts.mismatches
  }
  for item in random_specs {
    let counts = run_documents_spec(item.args, item.sql_tokenize, documents, item.check_highlights, item.label)?
    print f"documents {counts.name}: comparisons={counts.comparisons} mismatches={counts.mismatches}"
    totals.comparisons += counts.comparisons
    totals.mismatches += counts.mismatches
  }
  let matrix = run_category_matrix()?
  print f"category_matrix: comparisons={matrix.comparisons} mismatches={matrix.mismatches}"
  totals.comparisons += matrix.comparisons
  totals.mismatches += matrix.mismatches
  let invalid = check_invalid_options()
  print f"invalid_options: comparisons={invalid.comparisons} mismatches={invalid.mismatches}"
  totals.comparisons += invalid.comparisons
  totals.mismatches += invalid.mismatches
  let negative = negative_control()
  print f"negative_control: comparisons={negative.comparisons} mismatches={negative.mismatches}"
  if negative.comparisons == 0 or negative.mismatches != 1 {
    print "NEGATIVE CONTROL FAILED: deliberately wrong expectation was not caught"
    exit 1
  }
  print f"total: comparisons={totals.comparisons} mismatches={totals.mismatches}"
  if totals.comparisons == 0 {
    print "TOKENIZER REFERENCE FAILED: zero comparisons"
    exit 1
  }
  if totals.mismatches > 0 {
    print "TOKENIZER REFERENCE FAILED"
    exit 1
  }
  print "TOKENIZER REFERENCE PASSED"
}
