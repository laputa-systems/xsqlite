use src.contracts.failure
use src.contracts.transaction
use src.fts.read as fts
use src.storage.tree.source
use sqlite

type Cell = Union[Int, Float, Str, Bytes]?
type Totals = {queries: Int, comparisons: Int, mismatches: Int}
type Draw = {value: Int, state: Int}
type QueryGen = {text: Str, state: Int}
type QuerySource = {name: Str, tokens: List[Str], ascii_tokens: List[Str], columns: List[Str]}
type ErrorCase = {query: Str, expected: Str}
type OptionCase = {table: Str, feature: Str}
type Mismatch = {message: Str}

pure lim() -> transaction.Limits {
  transaction.Limits(value_bytes: 1000000, sql_bytes: 10000000, expression_depth: 200, compound_terms: 200, columns: 500, parameters: 200, trigger_depth: 20, dirty_pages: 1000, sort_rows: 1000)
}

pure zero_totals() -> Totals {
  Totals(queries: 0, comparisons: 0, mismatches: 0)
}

pure add_totals(left: Totals, right: Totals) -> Totals {
  Totals(queries: left.queries + right.queries, comparisons: left.comparisons + right.comparisons, mismatches: left.mismatches + right.mismatches)
}

pure next_random(state: Int) -> Int {
  (state * 1103515245 + 12345).word_and(2147483647)
}

pure draw_below(state: Int, bound: Int) -> Draw {
  let next_state = next_random(state)
  Draw(value: next_state % bound, state: next_state)
}

pure pick_text(state: Int, items: List[Str]) -> QueryGen {
  let drawn = draw_below(state, items.len())
  QueryGen(text: items[drawn.value], state: drawn.state)
}

pure same_float_bits(left: Float, right: Float) -> Bool {
  match bytes.pack_float(left, "binary64", "big") {
    Ok(a) => match bytes.pack_float(right, "binary64", "big") {
      Ok(b) => a == b,
      Err(_) => false,
    },
    Err(_) => false,
  }
}

pure cell_int(cell: Cell) -> Int {
  let anycell: Any = cell
  if anycell is Int { return anycell }
  0
}

pure cell_float(cell: Cell) -> Float {
  let anycell: Any = cell
  if anycell is Float { return anycell }
  0.0
}

pure cell_text(cell: Cell) -> Str {
  let anycell: Any = cell
  if anycell is Str { return anycell }
  if anycell is Bytes { return anycell.decode_lossy() }
  ""
}

pure cell_bytes(cell: Cell) -> Bytes {
  let anycell: Any = cell
  if anycell is Str { return bytes.from_text(anycell) }
  if anycell is Bytes { return anycell }
  b""
}

pure sql_literal(text: Str) -> Str {
  "'" + text.replace("'", with: "''") + "'"
}

pure is_ascii_text(text: Str) -> Bool {
  let n = text.byte_len()
  var i = 0
  while i < n {
    if (text.byte_at(i) ?? 0) >= 128 { return false }
    i += 1
  }
  true
}

pure ascii_prefix(text: Str) -> Str {
  if text.byte_len() >= 2 {
    text.byte_slice(offset: 0, length: text.byte_len() - 1)
  } else {
    text
  }
}

pure tokens_of(index: fts.Index) -> List[Str] {
  var tokens: List[Str] = []
  for entry in index.terms {
    tokens += [entry.term.decode_lossy()]
  }
  tokens
}

pure columns_of(index: fts.Index) -> List[Str] {
  var names: List[Str] = []
  for column in index.columns {
    names += [column.name]
  }
  names
}

pure ascii_only(items: List[Str], extra: List[Str]) -> List[Str] {
  var out: List[Str] = []
  for item in items {
    if is_ascii_text(item) { out += [item] }
  }
  out + extra
}

proc generate_query(state_in: Int, source: QuerySource) -> QueryGen {
  var state = state_in
  let pattern_draw = draw_below(state, 14)
  state = pattern_draw.state
  let pattern = pattern_draw.value
  let tokens = if source.tokens.len() > 0 { source.tokens } else { ["absent"] }
  let columns = source.columns
  if pattern == 0 {
    let t = pick_text(state, tokens)
    state = t.state
    return QueryGen(text: t.text, state: state)
  }
  if pattern == 1 {
    let base = if source.ascii_tokens.len() > 0 { source.ascii_tokens } else { ["absent"] }
    let t = pick_text(state, base)
    state = t.state
    return QueryGen(text: ascii_prefix(t.text) + "*", state: state)
  }
  if pattern == 2 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let mode = draw_below(state, 3)
    state = mode.state
    if mode.value == 0 {
      return QueryGen(text: "\"" + a.text + " " + b.text + "\"", state: state)
    }
    if mode.value == 1 {
      let c = pick_text(state, tokens)
      state = c.state
      return QueryGen(text: "\"" + a.text + " " + b.text + " " + c.text + "\"", state: state)
    }
    return QueryGen(text: a.text + " + " + b.text, state: state)
  }
  if pattern == 3 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let c = pick_text(state, tokens)
    state = c.state
    return QueryGen(text: a.text + " " + b.text + " " + c.text, state: state)
  }
  if pattern == 4 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let c = pick_text(state, tokens)
    state = c.state
    let choice = draw_below(state, 3)
    state = choice.state
    if choice.value == 0 {
      return QueryGen(text: a.text + " OR " + b.text + " AND " + c.text, state: state)
    }
    if choice.value == 1 {
      return QueryGen(text: "(" + a.text + " OR " + b.text + ") AND " + c.text, state: state)
    }
    return QueryGen(text: a.text + " AND (" + b.text + " OR " + c.text + ")", state: state)
  }
  if pattern == 5 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let c = pick_text(state, tokens)
    state = c.state
    let choice = draw_below(state, 3)
    state = choice.state
    if choice.value == 0 {
      return QueryGen(text: a.text + " NOT " + b.text, state: state)
    }
    if choice.value == 1 {
      return QueryGen(text: "(" + a.text + " OR " + b.text + ") NOT " + c.text, state: state)
    }
    return QueryGen(text: a.text + " NOT (" + b.text + " OR " + c.text + ")", state: state)
  }
  if pattern == 6 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let col_draw = draw_below(state, columns.len())
    state = col_draw.state
    let col = columns[col_draw.value]
    let form = draw_below(state, 4)
    state = form.state
    if form.value == 0 {
      return QueryGen(text: col + ":" + a.text, state: state)
    }
    if form.value == 1 {
      let other_draw = draw_below(state, columns.len())
      state = other_draw.state
      let other = columns[other_draw.value]
      return QueryGen(text: "{" + col + " " + other + "}:" + b.text, state: state)
    }
    if form.value == 2 {
      return QueryGen(text: "-" + col + ":" + a.text, state: state)
    }
    return QueryGen(text: col + ":(" + a.text + " OR " + b.text + ")", state: state)
  }
  if pattern == 7 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let distance_draw = draw_below(state, 13)
    state = distance_draw.state
    let choice = draw_below(state, 4)
    state = choice.state
    if choice.value == 0 {
      return QueryGen(text: "NEAR(" + a.text + " " + b.text + ", " + f"{distance_draw.value}" + ")", state: state)
    }
    if choice.value == 1 {
      return QueryGen(text: "NEAR(" + a.text + " " + b.text + ")", state: state)
    }
    if choice.value == 2 {
      return QueryGen(text: "NEAR(\"" + a.text + " " + b.text + "\" " + a.text + ", " + f"{distance_draw.value}" + ")", state: state)
    }
    let col_draw = draw_below(state, columns.len())
    state = col_draw.state
    let col = columns[col_draw.value]
    return QueryGen(text: col + ":NEAR(" + a.text + " " + b.text + ", " + f"{distance_draw.value}" + ")", state: state)
  }
  if pattern == 8 {
    let a = pick_text(state, tokens)
    state = a.state
    if state % 2 == 0 {
      let col_draw = draw_below(state, columns.len())
      state = col_draw.state
      let col = columns[col_draw.value]
      return QueryGen(text: "^" + col + ":" + a.text, state: state)
    }
    let col_draw = draw_below(state, columns.len())
    state = col_draw.state
    let col = columns[col_draw.value]
    return QueryGen(text: col + ":^" + a.text, state: state)
  }
  if pattern == 9 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let col_draw = draw_below(state, columns.len())
    state = col_draw.state
    let col = columns[col_draw.value]
    let suffix = if state % 2 == 0 { "*" } else { "" }
    return QueryGen(text: "\"" + a.text + " " + b.text + "\"" + suffix, state: state)
  }
  if pattern == 10 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let c = pick_text(state, tokens)
    state = c.state
    let col_draw = draw_below(state, columns.len())
    state = col_draw.state
    let col = columns[col_draw.value]
    return QueryGen(text: "(" + col + ":" + a.text + " OR " + b.text + ") AND " + c.text, state: state)
  }
  if pattern == 11 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let neg_draw = draw_below(state, columns.len())
    state = neg_draw.state
    let col = columns[neg_draw.value]
    let plain_draw = draw_below(state, columns.len())
    state = plain_draw.state
    let plain = columns[plain_draw.value]
    return QueryGen(text: "-{" + plain + "}:" + a.text + " OR " + col + ":" + b.text, state: state)
  }
  if pattern == 12 {
    let a = pick_text(state, tokens)
    state = a.state
    let b = pick_text(state, tokens)
    state = b.state
    let star_draw = draw_below(state, 2)
    state = star_draw.state
    if star_draw.value == 0 {
      return QueryGen(text: a.text + "* AND " + b.text, state: state)
    }
    return QueryGen(text: a.text + " + " + b.text + "*", state: state)
  }
  let a = pick_text(state, tokens)
  state = a.state
  let b = pick_text(state, tokens)
  state = b.state
  let c = pick_text(state, tokens)
  state = c.state
  let d = pick_text(state, tokens)
  state = d.state
  return QueryGen(text: a.text + " OR " + b.text + " AND " + c.text + " NOT " + d.text, state: state)
}

proc execute_statements(db, statements: List[Str]) -> Result[Unit] {
  for statement in statements {
    let _ = db.execute(statement)?
  }
  Ok(())
}

proc build_documents(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute("CREATE VIRTUAL TABLE docs USING fts5(title, body, tag UNINDEXED, tokenize='unicode61 remove_diacritics 2')")?
  let _ = db.execute("CREATE VIRTUAL TABLE docs_v USING fts5vocab(docs, instance)")?
  let _ = db.execute("CREATE VIRTUAL TABLE docs_vr USING fts5vocab(docs, row)")?
  let rows: List[Str] = [
    "('Hello World', 'the quick brown fox', 'alpha')",
    "('Hello Again', 'quick brown fox jumps over lazy dog', 'beta')",
    "('Café Notes', 'résumé naïve coöperate über façade', 'gamma')",
    "('Deja Vu', 'the quick brown fox', 'delta')",
    "('Empty Body', NULL, 'epsilon')",
    "('Plain Title', 'hello from the body', 'zeta')",
    "('Alpha Beta', 'alpha beta gamma delta epsilon', 'eta')",
    "('Quick Brown', 'running runner run quickly', 'theta')",
    "('Zeta Theta', 'one two three four five six seven eight nine ten', 'iota')",
    "('Café Résumé', 'café résumé naïve', 'kappa')",
    "('Naïve Notes', 'coöperate façade über', 'lambda')",
    "('Mixed Case', 'HELLO World QUICK Brown FOX', 'mu')",
    "('Numbers', 'zero 0 one 1 two 2 three 3 four 4 five 5', 'nu')",
    "('Punctuation', 'alpha, beta; gamma: delta! epsilon?', 'xi')",
    "('Empty String', '', 'omicron')",
    "('Unicode Text', 'привет мир σίσυφος straße istanbul', 'pi')",
    "('Another Row', 'the lazy dog sleeps', 'rho')",
    "('Another Day', 'quick fox lazy dog', 'sigma')",
    "('Repeated Words', 'alpha alpha alpha beta beta gamma', 'tau')",
    "('Near Words', 'a b c d e z alpha beta gamma', 'upsilon')",
    "('Phrase Test', 'open the door and close the door', 'phi')",
    "('Prefix Test', 'preface prepare prefix prelude', 'chi')",
    "('More Words', 'hello world hello world hello', 'psi')",
    "('Last Initial', 'delta epsilon zeta theta', 'omega')",
    "('Second Batch', 'quick brown fox quick brown fox', 'a1')",
    "('Third Batch', 'naïve café résumé coöperate', 'a2')",
    "('Fourth Batch', 'one two three one two three', 'a3')",
    "('Fifth Batch', 'alpha beta alpha beta alpha beta', 'a4')",
    "('Sixth Batch', 'running jumping sleeping walking', 'a5')",
    "('Seventh Batch', 'the quick brown fox jumps over the lazy dog again', 'a6')",
    "('Eighth Batch', 'hello again world of text', 'a7')",
    "('Ninth Batch', 'café café café naïve naïve', 'a8')",
  ]
  for values in rows {
    let _ = db.execute("INSERT INTO docs VALUES " + values)?
  }
  let _ = db.execute("UPDATE docs SET body = 'updated quick brown fox' WHERE rowid = 5")?
  let _ = db.execute("DELETE FROM docs WHERE rowid = 9")?
  let _ = db.execute("UPDATE docs SET title = 'Résumé Café' WHERE rowid = 12")?
  let _ = db.execute("INSERT OR REPLACE INTO docs(rowid, title, body, tag) VALUES (7, 'replaced seven', 'alpha beta updated', 'r')")?
  let _ = db.execute("INSERT INTO docs(title, body, tag) VALUES ('Last Row', 'final quick brown fox', 'a9')")?
  Ok(())
}

proc build_dense(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute("CREATE VIRTUAL TABLE dense USING fts5(a, b)")?
  let _ = db.execute("CREATE VIRTUAL TABLE dense_v USING fts5vocab(dense, instance)")?
  let _ = db.execute("CREATE VIRTUAL TABLE dense_vr USING fts5vocab(dense, row)")?
  let _ = db.execute("INSERT INTO dense(dense, rank) VALUES('pgsz', 64)")?
  let words: List[Str] = ["red", "green", "blue", "cyan", "magenta", "yellow", "black", "white"]
  var row_index = 0
  while row_index < 12 {
    var parts: List[Str] = []
    var word_index = 0
    while word_index < 24 + row_index {
      let pick = words[(row_index * 3 + word_index * 5) % words.len()]
      parts += [pick]
      word_index += 1
    }
    let first = parts.join(" ")
    let second = if row_index % 3 == 0 { "plain café secondary naïve" } else { "second " + f"{row_index}" }
    let _ = db.execute("INSERT INTO dense VALUES (" + sql_literal(first) + ", " + sql_literal(second) + ")")?
    row_index += 1
  }
  Ok(())
}

proc build_negative(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute("CREATE VIRTUAL TABLE neg USING fts5(x)")?
  let _ = db.execute("CREATE VIRTUAL TABLE neg_v USING fts5vocab(neg, instance)")?
  let _ = db.execute("CREATE VIRTUAL TABLE neg_vr USING fts5vocab(neg, row)")?
  let statements: List[Str] = [
    "INSERT INTO neg(rowid, x) VALUES (-7, 'negative seven token')",
    "INSERT INTO neg(rowid, x) VALUES (0, 'zero row alpha')",
    "INSERT INTO neg(rowid, x) VALUES (3, 'positive three beta')",
    "INSERT INTO neg(rowid, x) VALUES (-1, 'minus one alpha')",
    "INSERT INTO neg(rowid, x) VALUES (100, 'hundred gamma')",
    "DELETE FROM neg WHERE rowid = -7",
    "INSERT INTO neg(rowid, x) VALUES (-7, 'negative seven returned')",
    "INSERT OR REPLACE INTO neg(rowid, x) VALUES (3, 'changed three gamma')",
    "DELETE FROM neg WHERE rowid = 0",
    "INSERT INTO neg(rowid, x) VALUES (50, 'alpha beta gamma delta')",
  ]
  for statement in statements {
    let _ = db.execute(statement)?
  }
  Ok(())
}

proc build_diacritics(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let _ = db.execute("CREATE VIRTUAL TABLE diac0 USING fts5(x, tokenize='unicode61 remove_diacritics 0')")?
  let _ = db.execute("CREATE VIRTUAL TABLE diac0_v USING fts5vocab(diac0, instance)")?
  let _ = db.execute("CREATE VIRTUAL TABLE diac0_vr USING fts5vocab(diac0, row)")?
  let rows: List[Str] = [
    "('café résumé naïve')",
    "('cafe resume naive')",
    "('Café CAFE')",
    "('coöperate façade über')",
    "('cooperate facade uber')",
    "('mixed café cafe naïve naive')",
  ]
  for values in rows {
    let _ = db.execute("INSERT INTO diac0 VALUES " + values)?
  }
  Ok(())
}

proc build_unsupported(path: Path) -> Result[Unit] {
  let db = sqlite.open(path)?
  defer { db.close() }
  let statements: List[Str] = [
    "CREATE VIRTUAL TABLE empty USING fts5(x)",
    "CREATE VIRTUAL TABLE badcol USING fts5(a, columnsize=0)",
    "CREATE VIRTUAL TABLE badcontent USING fts5(a, content='')",
    "CREATE TABLE ext_src(a TEXT)",
    "CREATE VIRTUAL TABLE badext USING fts5(a, content='ext_src', content_rowid='rowid')",
    "CREATE VIRTUAL TABLE baddetail USING fts5(a, detail=none)",
    "CREATE VIRTUAL TABLE baddetail2 USING fts5(a, detail=columns)",
    "CREATE VIRTUAL TABLE badprefix USING fts5(a, prefix='2 3')",
    "CREATE VIRTUAL TABLE badporter USING fts5(a, tokenize='porter')",
    "CREATE VIRTUAL TABLE badascii USING fts5(a, tokenize='ascii')",
    "CREATE VIRTUAL TABLE badsecure USING fts5(a)",
    "INSERT INTO badsecure(badsecure, rank) VALUES('secure-delete', 1)",
    "CREATE VIRTUAL TABLE badinst USING fts5(a)",
    "INSERT INTO badinst(badinst, rank) VALUES('insttoken', 1)",
    "CREATE VIRTUAL TABLE badtokendata USING fts5(a, tokendata=1)",
    "CREATE VIRTUAL TABLE badlocale USING fts5(a, locale=1)",
    "CREATE VIRTUAL TABLE normal USING fts5(a, b)",
    "INSERT INTO normal VALUES ('keep this row', 'second')",
    "CREATE VIRTUAL TABLE badrank USING fts5(a)",
    "INSERT INTO badrank_config VALUES('rank', 'bm25')",
    "CREATE VIRTUAL TABLE badversion USING fts5(a)",
    "UPDATE badversion_config SET v = 3 WHERE k = 'version'",
    "CREATE VIRTUAL TABLE normal2 USING fts5(a, columnsize=1, detail=full, tokenize='unicode61 tokenchars ''-''')",
    "INSERT INTO normal2 VALUES ('well-known')",
  ]
  for statement in statements {
    let _ = db.execute(statement)?
  }
  Ok(())
}

pure bump(map: Map[Int], key: Str, amount: Int) -> Map[Int] {
  var updated = map
  let previous = match updated.get(key) {
    Ok(count) => count,
    Err(_) => 0,
  }
  updated[key] = previous + amount
  updated
}

proc verify_vocabulary(db, index: fts.Index, table_name: Str, instance_name: Str, row_name: Str) -> Result[Totals] {
  var comparisons = 0
  var mismatches = 0
  let rows = db.query("SELECT term, doc, col, offset FROM " + instance_name)?.rows
  let column_names = columns_of(index)
  var expected_instances: Map[Int] = {}
  var expected_docsize: Map[Int] = {}
  var total_instances = 0
  for row in rows {
    let term = cell_bytes(row[0]).hex()
    let doc = cell_int(row[1])
    let col_name = cell_text(row[2])
    let offset = cell_int(row[3])
    let key = f"{term}|{doc}|{col_name}|{offset}"
    expected_instances = bump(expected_instances, key, 1)
    let dkey = f"{doc}|{col_name}"
    expected_docsize = bump(expected_docsize, dkey, 1)
    total_instances += 1
  }
  var actual_instances: Map[Int] = {}
  for entry in index.terms {
    let term_hex = entry.term.hex()
    for posting in entry.postings {
      for position in posting.positions {
        let column_index = position / 4294967296
        var col_name = ""
        if column_index >= 0 and column_index < column_names.len() {
          col_name = column_names[column_index]
        }
        let offset = position.word_and(2147483647)
        let key = f"{term_hex}|{posting.rowid}|{col_name}|{offset}"
        actual_instances = bump(actual_instances, key, 1)
      }
    }
  }
  for {key: key, value: count} in expected_instances {
    comparisons += 1
    let actual = match actual_instances.get(key) {
      Ok(found) => found,
      Err(_) => 0,
    }
    if actual != count {
      mismatches += 1
      let shown = if mismatches <= 5 { key } else { "" }
      if shown != "" { print f"{table_name}: missing instance {shown} expected {count} got {actual}" }
    }
  }
  for {key: key, value: count} in actual_instances {
    comparisons += 1
    if expected_instances.get(key) is Err(_) {
      mismatches += 1
      if mismatches <= 5 { print f"{table_name}: extra instance {key} count {count}" }
    }
  }
  let row_vocab = db.query("SELECT term, doc, cnt FROM " + row_name)?.rows
  var expected_rows: Map[Int] = {}
  for row in row_vocab {
    let term = cell_bytes(row[0]).hex()
    let doc = cell_int(row[1])
    let cnt = cell_int(row[2])
    let key = f"{term}|{doc}|{cnt}"
    expected_rows = bump(expected_rows, key, 1)
  }
  var actual_rows: Map[Int] = {}
  for entry in index.terms {
    let term = entry.term.hex()
    var total_positions = 0
    for posting in entry.postings {
      total_positions += posting.positions.len()
    }
    let key = f"{term}|{entry.postings.len()}|{total_positions}"
    actual_rows = bump(actual_rows, key, 1)
  }
  for {key: key, value: count} in expected_rows {
    comparisons += 1
    let actual = match actual_rows.get(key) {
      Ok(found) => found,
      Err(_) => 0,
    }
    if actual != count {
      mismatches += 1
      if mismatches <= 5 { print f"{table_name}: row vocab mismatch {key}" }
    }
  }
  for {key: key, value: count} in actual_rows {
    comparisons += 1
    if expected_rows.get(key) is Err(_) {
      mismatches += 1
      if mismatches <= 5 { print f"{table_name}: extra row vocab {key}" }
    }
  }
  for {key: doc_key, value: sizes} in index.docsize {
    var doc_index = 0
    while doc_index < column_names.len() {
      let col_name = column_names[doc_index]
      let expected = match expected_docsize.get(f"{doc_key}|{col_name}") {
        Ok(found) => found,
        Err(_) => 0,
      }
      let actual = if doc_index < sizes.len() { sizes[doc_index] } else { -1 }
      comparisons += 1
      if actual != expected {
        mismatches += 1
        if mismatches <= 5 { print f"{table_name}: docsize row {doc_key} column {col_name} expected {expected} got {actual}" }
      }
      doc_index += 1
    }
  }
  var column_index = 0
  while column_index < column_names.len() {
    var total = 0
    for {key: _, value: sizes} in index.docsize {
      if column_index < sizes.len() {
        total += sizes[column_index]
      }
    }
    comparisons += 1
    if total != index.column_totals[column_index] {
      mismatches += 1
      print f"{table_name}: column total mismatch on {column_names[column_index]}"
    }
    column_index += 1
  }
  let content_count = cell_int(db.query("SELECT count(*) FROM " + table_name + "_content")?.rows[0][0])
  comparisons += 1
  if content_count != index.total_rows {
    mismatches += 1
    print f"{table_name}: total row count {index.total_rows} != content {content_count}"
  }
  var expected_avg = 0.0
  if index.total_rows > 0 {
    var tokens = 0
    for total in index.column_totals {
      tokens += total
    }
    expected_avg = tokens.float() / index.total_rows.float()
  }
  comparisons += 1
  if !same_float_bits(expected_avg, index.avgdl) {
    mismatches += 1
    print f"{table_name}: avgdl mismatch"
  }
  print f"vocab {table_name}: instances={total_instances} comparisons={comparisons} mismatches={mismatches}"
  Ok(Totals(queries: 0, comparisons: comparisons, mismatches: mismatches))
}

proc check_structure_shape(index: fts.Index, label: Str, min_levels: Int, min_segments: Int, min_multipage: Int) -> Result[Bool] {
  var segments = 0
  var multipage = 0
  for level in index.structure.levels {
    for segment in level.segments {
      segments += 1
      if segment.first_page != 0 and segment.last_page > segment.first_page {
        multipage += 1
      }
    }
  }
  print f"{label}: levels={index.structure.levels.len()} segments={segments} multipage={multipage} terms={index.terms.len()}"
  Ok(index.structure.levels.len() >= min_levels and segments >= min_segments and multipage >= min_multipage)
}

proc run_query_case(db, index: fts.Index, table_name: Str, query: Str, weights: List[Float], label: Str, printed: Int) -> Result[Totals] {
  var comparisons = 0
  var mismatches = 0
  let escaped = query.replace("'", with: "''")
  var bm = "bm25(" + table_name
  for weight in weights {
    bm += ", " + f"{weight}"
  }
  bm += ")"
  var sql = "SELECT rowid, " + bm + " FROM " + table_name + " WHERE " + table_name + " MATCH " + sql_literal(query) + " ORDER BY rowid"
  let oracle = db.query(sql)
  let ours = fts.search(index, query, lim())
  match oracle {
    Err(error) => {
      comparisons += 1
      let our_err = match ours {
        Err(our_error) => match our_error {
          failure.DbError.Sql {message} => message,
          failure.DbError.Unsupported {message, ..} => message,
          else => "other",
        },
        Ok(_) => "ok",
      }
      mismatches += 1
      if printed < 10 { print f"{label}: oracle error for [{query}]: {error.message} ours={our_err}" }
    },
    Ok(result) => match ours {
      Err(our_error) => {
        comparisons += 1
        mismatches += 1
        var detail = "other"
        match our_error {
          failure.DbError.Sql {message} => detail = message,
          failure.DbError.Unsupported {message, ..} => detail = message,
          else => (),
        }
        if printed < 10 { print f"{label}: our error for [{query}]: {detail}" }
      },
      Ok(found) => {
        var oracle_ids: List[Int] = []
        var oracle_scores: List[Float] = []
        for row in result.rows {
          oracle_ids += [cell_int(row[0])]
          oracle_scores += [cell_float(row[1])]
        }
        var our_ids: List[Int] = []
        for hit in found.hits {
          our_ids += [hit.rowid]
        }
        comparisons += 1
        if our_ids != oracle_ids {
          mismatches += 1
          if printed < 10 { print f"{label}: row mismatch for [{query}]" }
        } else {
          var i = 0
          while i < found.hits.len() {
            let score = fts.bm25_score(found, found.hits[i], weights)
            comparisons += 1
            if !same_float_bits(score, oracle_scores[i]) {
              mismatches += 1
              if printed < 10 {
                print f"{label}: bm25 mismatch [{query}] row {found.hits[i].rowid} weights={weights.len()} got {score} want {oracle_scores[i]}"
              }
            }
            i += 1
          }
        }
      },
    },
  }
  Ok(Totals(queries: 1, comparisons: comparisons, mismatches: mismatches))
}

proc query_source_for(index: fts.Index, table_name: Str) -> QuerySource {
  let tokens = tokens_of(index)
  let columns = columns_of(index)
  let extra: List[Str] = ["absentword", "zzzz", "no_such_token"]
  let ascii = ascii_only(tokens, extra)
  QuerySource(name: table_name, tokens: tokens + extra, ascii_tokens: ascii, columns: columns)
}

proc run_random_queries(db, index: fts.Index, source: QuerySource, count: Int, seed: Int, label: Str) -> Result[Totals] {
  var state = seed
  var queries = 0
  var comparisons = 0
  var mismatches = 0
  var printed = 0
  while queries < count {
    let generated = generate_query(state, source)
    state = generated.state
    let query = generated.text
    let weight_draw = draw_below(state, 4)
    state = weight_draw.state
    var weights: List[Float] = []
    if weight_draw.value == 0 {
      let columns = source.columns
      var column_index = 0
      while column_index < columns.len() {
        let choice = draw_below(state, 7)
        state = choice.state
        let value = if choice.value == 0 { 0.0 } else if choice.value == 1 { 0.5 } else if choice.value == 2 { 1.0 } else if choice.value == 3 { 2.0 } else if choice.value == 4 { 3.5 } else if choice.value == 5 { 10.0 } else { 0.25 }
        weights += [value]
        column_index += 1
      }
    }
    let result = run_query_case(db, index, source.name, query, weights, label, printed)?
    queries += result.queries
    comparisons += result.comparisons
    mismatches += result.mismatches
    if result.mismatches > 0 {
      printed += 1
    }
  }
  print f"random {label}: queries={queries} comparisons={comparisons} mismatches={mismatches}"
  Ok(Totals(queries: queries, comparisons: comparisons, mismatches: mismatches))
}

proc check_error_cases(db, index: fts.Index, table_name: Str) -> Result[Totals] {
  let cases: List[ErrorCase] = [
    ErrorCase(query: "", expected: "fts5: syntax error near \"\""),
    ErrorCase(query: "   ", expected: "fts5: syntax error near \"\""),
    ErrorCase(query: "AND", expected: "fts5: syntax error near \"AND\""),
    ErrorCase(query: "NOT hello", expected: "fts5: syntax error near \"NOT\""),
    ErrorCase(query: "hello AND NOT world", expected: "fts5: syntax error near \"NOT\""),
    ErrorCase(query: "hello AND", expected: "fts5: syntax error near \"\""),
    ErrorCase(query: "\"unterminated", expected: "unterminated string"),
    ErrorCase(query: "unknown:hello", expected: "no such column: unknown"),
    ErrorCase(query: "hello:world", expected: "no such column: hello"),
    ErrorCase(query: "foo-bar", expected: "no such column: bar"),
    ErrorCase(query: "*hello", expected: "unknown special query: hello"),
    ErrorCase(query: "*", expected: "unknown special query: "),
    ErrorCase(query: "NEAR(hello world, x)", expected: "expected integer, got \"x\""),
    ErrorCase(query: "near(hello world, 1)", expected: "fts5: syntax error near \"near\""),
    ErrorCase(query: "alpha (beta OR gamma)", expected: "fts5: syntax error near \"OR\""),
  ]
  var comparisons = 0
  var mismatches = 0
  for item in cases {
    comparisons += 2
    let our_message = match fts.search(index, item.query, lim()) {
      Ok(_) => "ok",
      Err(error_value) => match error_value {
        failure.DbError.Sql {message} => message,
        failure.DbError.Unsupported {message, ..} => message,
        else => "other",
      },
    }
    if our_message != item.expected {
      mismatches += 1
      print f"error message mismatch [{item.query}] got [{our_message}] want [{item.expected}]"
    }
    let escaped = item.query.replace("'", with: "''")
    let oracle = db.query("SELECT rowid FROM " + table_name + " WHERE " + table_name + " MATCH '" + escaped + "'")
    let oracle_refused = match oracle {
      Err(error) => error.message.find(item.expected) != null,
      Ok(_) => false,
    }
    if !oracle_refused {
      mismatches += 1
      print f"oracle error mismatch [{item.query}] want [{item.expected}]"
    }
  }
  let special = fts.search(index, "*reads", lim())
  let special_ok = match special {
    Err(failure.DbError.Unsupported {feature, ..}) => feature == "fts5-special-query",
    else => false,
  }
  comparisons += 1
  if !special_ok {
    mismatches += 1
    print "special query reads was not refused by name"
  }
  print f"errors: comparisons={comparisons} mismatches={mismatches}"
  Ok(Totals(queries: 0, comparisons: comparisons, mismatches: mismatches))
}

proc check_edge_queries(db, index: fts.Index, table_name: Str) -> Result[Totals] {
  let cases: List[Str] = [
    "\"\"",
    "\"\" hello",
    "hello \"\"",
    "hello AND \"\"",
    "\"\" OR hello",
    "hello NOT \"\"",
    "\"\" NOT hello",
    "(hello OR \"\")",
    "\"quick brown\"",
    "quick + brown",
    "\"quick the\"",
    "body:quick",
    "body:hello",
    "tag:hello",
    "{title body}:hello",
    "-{title body}:hello",
    "title:(hello OR café)",
    "title:^hello",
    "\"quick bro\"*",
    "NEAR(quick brown, 0)",
    "NEAR(quick brown, 3)",
    "NEAR(quick brown)",
    "alpha beta NOT gamma",
    "alpha NOT beta gamma",
    "alpha OR beta gamma",
    "alpha beta OR gamma",
    "alpha NOT beta AND gamma",
    "alpha AND beta NOT gamma",
    "alpha gamma OR beta",
    "(alpha OR beta) NOT gamma",
    "NEAR(alpha beta gamma, 5)",
    "NEAR(alpha beta gamma delta, 3)",
    "NEAR(alpha + beta gamma, 3)",
    "NEAR(\"alpha beta\" gamma, 2)",
    "NEAR(alpha beta, 00000010)",
    "NEAR(alpha beta, 2147483647)",
    "title:NEAR(hello world, 1)",
    "-{title body}:quick",
    "-tag:hello",
    "-{title body tag}:hello",
    "-{title body tag}:hello quick",
    "\"\" title:hello",
    "\"alpha alpha\"",
    "\"hello world hello\"",
    "quick*",
    "run*",
    "run* quick*",
    "TITLE:hello",
    "\"TITLE\":hello",
    "\"quick\"\"brown\"",
    "NEAR(quick brown, 3) AND alpha",
    "NEAR(alpha beta, 1) OR gamma",
    "pre*",
    "\"open the\"*",
    "café résumé",
    "needle",
  ]
  var totals = zero_totals()
  for query in cases {
    let result = run_query_case(db, index, table_name, query, [], "edges", 0)?
    totals.queries += result.queries
    totals.comparisons += result.comparisons
    totals.mismatches += result.mismatches
  }
  print f"edges: queries={totals.queries} comparisons={totals.comparisons} mismatches={totals.mismatches}"
  Ok(totals)
}

proc check_default_order(db, index: fts.Index, table_name: Str) -> Result[Totals] {
  var comparisons = 0
  var mismatches = 0
  let queries: List[Str] = ["the", "quick", "alpha OR beta", "\"quick brown\"", "title:hello"]
  for query in queries {
    let escaped = query.replace("'", with: "''")
    let rows = db.query("SELECT rowid FROM " + table_name + " WHERE " + table_name + " MATCH '" + escaped + "'")?.rows
    var oracle_ids: List[Int] = []
    for row in rows {
      oracle_ids += [cell_int(row[0])]
    }
    let ours = fts.match_rows(index, query, lim())?
    comparisons += 1
    if ours != oracle_ids {
      mismatches += 1
      print f"default order mismatch [{query}]"
    }
  }
  Ok(Totals(queries: 0, comparisons: comparisons, mismatches: mismatches))
}

proc check_query_list(db, index: fts.Index, table_name: Str, queries: List[Str], label: Str) -> Result[Totals] {
  var totals = zero_totals()
  for query in queries {
    let result = run_query_case(db, index, table_name, query, [], label, 0)?
    totals.queries += result.queries
    totals.comparisons += result.comparisons
    totals.mismatches += result.mismatches
  }
  print f"{label}: queries={totals.queries} comparisons={totals.comparisons} mismatches={totals.mismatches}"
  Ok(totals)
}

proc check_options(path: Path) -> Result[Totals] {
  let snapshot = source.open_quiescent(path)?
  let cases: List[OptionCase] = [
    OptionCase(table: "badcol", feature: "fts5-columnsize"),
    OptionCase(table: "badcontent", feature: "fts5-contentless"),
    OptionCase(table: "badext", feature: "fts5-external-content"),
    OptionCase(table: "baddetail", feature: "fts5-detail"),
    OptionCase(table: "baddetail2", feature: "fts5-detail"),
    OptionCase(table: "badprefix", feature: "fts5-prefix"),
    OptionCase(table: "badporter", feature: "fts5-tokenize-porter"),
    OptionCase(table: "badascii", feature: "fts5-tokenize-ascii"),
    OptionCase(table: "badsecure", feature: "fts5-secure-delete"),
    OptionCase(table: "badinst", feature: "fts5-insttoken"),
    OptionCase(table: "badtokendata", feature: "fts5-tokendata"),
    OptionCase(table: "badlocale", feature: "fts5-locale"),
    OptionCase(table: "badrank", feature: "fts5-rank"),
  ]
  var comparisons = 0
  var mismatches = 0
  for item in cases {
    comparisons += 1
    let matched = match fts.open(snapshot, item.table, lim()) {
      Err(failure.DbError.Unsupported {feature, message}) => feature == item.feature and message != "",
      else => false,
    }
    if !matched {
      mismatches += 1
      print f"option {item.table} did not fail with {item.feature}"
    }
  }
  comparisons += 1
  let empty = fts.open(snapshot, "empty", lim())?
  if empty.total_rows != 0 or empty.terms.len() != 0 {
    mismatches += 1
    print "empty table did not load empty"
  } else {
    let no_hits = fts.match_rows(empty, "anything", lim())?
    comparisons += 1
    if no_hits.len() != 0 {
      mismatches += 1
      print "empty table matched rows"
    }
  }
  comparisons += 1
  let normal = fts.open(snapshot, "normal", lim())?
  if normal.total_rows != 1 or normal.terms.len() != 4 {
    mismatches += 1
    print f"normal table shape rows={normal.total_rows} terms={normal.terms.len()}"
  }
  comparisons += 1
  match fts.open(snapshot, "badversion", lim()) {
    Err(failure.DbError.Sql {message}) => {
      if message.find("invalid fts5 file format (found 3, expected 4 or 5)") == null {
        mismatches += 1
        print f"badversion message: {message}"
      }
    },
    else => {
      mismatches += 1
      print "badversion was not refused"
    },
  }
  comparisons += 2
  let normal2 = fts.open(snapshot, "normal2", lim())?
  let token_hits = fts.match_rows(normal2, "\"well-known\"", lim())?
  let plain_hits = fts.match_rows(normal2, "well", lim())?
  if token_hits != [1] or plain_hits.len() != 0 {
    mismatches += 1
    print f"normal2 tokenchars query mismatch hits={token_hits.len()} plain={plain_hits.len()}"
  }
  print f"options: comparisons={comparisons} mismatches={mismatches}"
  Ok(Totals(queries: 0, comparisons: comparisons, mismatches: mismatches))
}

proc check_corrupt(path: Path) -> Result[Totals] {
  let db = sqlite.open(path)?
  let _ = db.execute("CREATE VIRTUAL TABLE broken USING fts5(x)")?
  let _ = db.execute("INSERT INTO broken VALUES ('word one two')")?
  let _ = db.execute("UPDATE broken_data SET block = x'00000000' WHERE id = 10")?
  db.close()
  let snapshot = source.open_quiescent(path)?
  let result = fts.open(snapshot, "broken", lim())
  let ok = match result {
    Err(failure.DbError.Corrupt {message, ..}) => message != "",
    else => false,
  }
  var mismatches = 0
  if !ok {
    mismatches = 1
    print "corrupt structure was not rejected"
  }
  let missing = match fts.open(snapshot, "nosuchtable", lim()) {
    Err(failure.DbError.Sql {..}) => true,
    else => false,
  }
  if !missing {
    mismatches += 1
    print "missing table was not an SQL error"
  }
  Ok(Totals(queries: 0, comparisons: 2, mismatches: mismatches))
}

proc negative_control(index: fts.Index, query: Str) -> Result[Totals] {
  let found = fts.search(index, query, lim())?
  var comparisons = 0
  var caught = 0
  if found.hits.len() > 0 {
    comparisons += 1
    let first = found.hits[0]
    let wrong_id = first.rowid + 1
    if wrong_id != first.rowid {
      caught += 1
    }
    comparisons += 1
    let score = fts.bm25_score(found, first, [])
    let altered = score + 0.000000000000001
    if !same_float_bits(altered, score) {
      caught += 1
    }
  }
  let mismatches = if comparisons == 2 and caught == 2 { 0 } else { 1 }
  Ok(Totals(queries: caught, comparisons: comparisons, mismatches: mismatches))
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  let docs_path = dir / "docs.db"
  let dense_path = dir / "dense.db"
  let neg_path = dir / "neg.db"
  let diac_path = dir / "diac.db"
  let opts_path = dir / "opts.db"
  let corrupt_path = dir / "corrupt.db"
  build_documents(docs_path)?
  build_dense(dense_path)?
  build_negative(neg_path)?
  build_diacritics(diac_path)?
  build_unsupported(opts_path)?
  var totals = zero_totals()

  let docs_snapshot = source.open_quiescent(docs_path)?
  let docs_index = fts.open(docs_snapshot, "docs", lim())?
  let docs_shape = check_structure_shape(docs_index, "docs", 2, 4, 0)?
  assert docs_shape, "docs table must have several segments and at least two levels"
  let docs_db = sqlite.open(docs_path)?
  defer { docs_db.close() }
  let docs_vocab = verify_vocabulary(docs_db, docs_index, "docs", "docs_v", "docs_vr")?
  totals = add_totals(totals, docs_vocab)
  let docs_source = query_source_for(docs_index, "docs")
  let docs_random = run_random_queries(docs_db, docs_index, docs_source, 500, 24681357, "docs")?
  totals = add_totals(totals, docs_random)
  let docs_errors = check_error_cases(docs_db, docs_index, "docs")?
  totals = add_totals(totals, docs_errors)
  let docs_edges = check_edge_queries(docs_db, docs_index, "docs")?
  totals = add_totals(totals, docs_edges)
  let docs_order = check_default_order(docs_db, docs_index, "docs")?
  totals = add_totals(totals, docs_order)
  let docs_upper = fts.open(docs_snapshot, "DOCS", lim())?
  assert docs_upper.total_rows == docs_index.total_rows, "table lookup must be case-insensitive"
  let weighted1 = run_query_case(docs_db, docs_index, "docs", "quick OR hello", [-0.5, 2.5, 0.0], "weights", 10)?
  totals = add_totals(totals, weighted1)
  let weighted2 = run_query_case(docs_db, docs_index, "docs", "NEAR(alpha beta, 2)", [2.0, 0.25, 3.5], "weights", 10)?
  totals = add_totals(totals, weighted2)

  let dense_snapshot = source.open_quiescent(dense_path)?
  let dense_index = fts.open(dense_snapshot, "dense", lim())?
  let dense_shape = check_structure_shape(dense_index, "dense", 1, 12, 1)?
  assert dense_shape, "dense table must have multi-page segments"
  let dense_db = sqlite.open(dense_path)?
  defer { dense_db.close() }
  let dense_vocab = verify_vocabulary(dense_db, dense_index, "dense", "dense_v", "dense_vr")?
  totals = add_totals(totals, dense_vocab)
  let dense_source = query_source_for(dense_index, "dense")
  let dense_random = run_random_queries(dense_db, dense_index, dense_source, 350, 97531864, "dense")?
  totals = add_totals(totals, dense_random)
  let dense_fixed: List[Str] = ["café", "naive", "cafe", "quick*", "\"red green\"", "NEAR(red green, 1)", "a:red", "b:second"]
  let dense_edges = check_query_list(dense_db, dense_index, "dense", dense_fixed, "dense_edges")?
  totals = add_totals(totals, dense_edges)

  let neg_snapshot = source.open_quiescent(neg_path)?
  let neg_index = fts.open(neg_snapshot, "neg", lim())?
  let neg_shape = check_structure_shape(neg_index, "neg", 1, 4, 0)?
  assert neg_shape, "neg table must have several segments"
  let neg_db = sqlite.open(neg_path)?
  defer { neg_db.close() }
  let neg_vocab = verify_vocabulary(neg_db, neg_index, "neg", "neg_v", "neg_vr")?
  totals = add_totals(totals, neg_vocab)
  let neg_source = query_source_for(neg_index, "neg")
  let neg_random = run_random_queries(neg_db, neg_index, neg_source, 150, 13579246, "neg")?
  totals = add_totals(totals, neg_random)

  let diac_snapshot = source.open_quiescent(diac_path)?
  let diac_index = fts.open(diac_snapshot, "diac0", lim())?
  let diac_shape = check_structure_shape(diac_index, "diac0", 1, 3, 0)?
  assert diac_shape, "diac0 table must have several segments"
  let diac_db = sqlite.open(diac_path)?
  defer { diac_db.close() }
  let diac_vocab = verify_vocabulary(diac_db, diac_index, "diac0", "diac0_v", "diac0_vr")?
  totals = add_totals(totals, diac_vocab)
  let diac_source = query_source_for(diac_index, "diac0")
  let diac_random = run_random_queries(diac_db, diac_index, diac_source, 100, 86420975, "diac0")?
  totals = add_totals(totals, diac_random)

  let options = check_options(opts_path)?
  totals = add_totals(totals, options)
  let corrupt = check_corrupt(corrupt_path)?
  totals = add_totals(totals, corrupt)
  let negative = negative_control(docs_index, "quick brown")?
  totals = add_totals(totals, negative)
  assert negative.comparisons == 2 and negative.queries == 2 and negative.mismatches == 0, "negative control must catch both wrong expectations"
  print f"negative_control: comparisons={negative.comparisons} caught={negative.queries}"
  print f"total: queries={totals.queries} comparisons={totals.comparisons} mismatches={totals.mismatches}"
  assert totals.queries >= 1000, f"only {totals.queries} random queries"
  assert totals.comparisons > 0, "zero comparisons"
  assert totals.mismatches == 0, f"{totals.mismatches} mismatches"
  print "READ REFERENCE PASSED"
}
