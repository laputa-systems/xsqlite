##! Reference tests for the index B-tree writer: create_root, insert, replace, delete and clear on snapshots of ordinary index and WITHOUT ROWID b-trees, checked against an in-memory ordered map, a page-accounting tree walk, and SQLite's PRAGMA integrity_check and ordered SELECT at page sizes 512, 4096 and 65536, including DESC and NOCASE keys, interior-entry deletes, overflow chains, crafted corrupt trees and negative controls.

use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.storage.codec.ordering
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.space
use src.storage.tree.index
use src.storage.tree.index_write
use src.storage.tree.source
use src.storage.tree.types as tree

type Entry = {key: List[value.Value], record: List[value.Value]}
type RunStats = {ops: Int, checks: Int}
type WalkStats = {pages: Int, rows: Int, max_depth: Int, interior_entries: Int}
type Frame = {
  page: Int,
  depth: Int,
  has_lo: Bool,
  lo: List[value.Value],
  has_hi: Bool,
  hi: List[value.Value],
}
type CheckedCell = {values: List[value.Value], overflow_pages: List[Int]}

pure lim(dirty_pages: Int) -> transaction.Limits {
  transaction.Limits(value_bytes: 0, sql_bytes: 0, expression_depth: 0, compound_terms: 0, columns: 0, parameters: 0, trigger_depth: 0, dirty_pages: dirty_pages, sort_rows: 0)
}

pure advance(seed: Int) -> Int {
  let next = (seed * 1103515245 + 12345) % 2147483648
  if next < 0 { next + 2147483648 } else { next }
}

pure octets(values: List[Int]) -> Bytes {
  bytes.from_ints(values) ?? bytes.from_text("")
}

pure zeroes(length: Int) -> Bytes {
  bytes.zero(length) ?? bytes.from_text("")
}

proc make_payload(length: Int, seed: Int) -> Result[Bytes] {
  if length == 0 {
    return Ok(bytes.from_text(""))
  }
  if length <= 8 {
    var small: List[Int] = []
    for i in range(length) {
      small += [(seed + i * 7) % 256]
    }
    return Ok(octets(small))
  }
  var head: List[Int] = []
  for i in range(4) {
    head += [(seed + i * 7) % 256]
  }
  var tail: List[Int] = []
  for i in range(4) {
    tail += [(seed * 3 + i * 11 + length) % 256]
  }
  Ok(bytes.concat([octets(head), zeroes(length - 8), octets(tail)]))
}

pure int_keys() -> List[ordering.KeyPart] {
  [ordering.KeyPart(collation: value.Binary, descending: false)]
}

pure composite_keys() -> List[ordering.KeyPart] {
  [
    ordering.KeyPart(collation: value.NoCase, descending: true),
    ordering.KeyPart(collation: value.Binary, descending: false),
  ]
}

pure secondary_keys() -> List[ordering.KeyPart] {
  [
    ordering.KeyPart(collation: value.Binary, descending: true),
    ordering.KeyPart(collation: value.NoCase, descending: false),
    ordering.KeyPart(collation: value.Binary, descending: false),
  ]
}

pure no_values() -> List[value.Value] {
  []
}

pure no_keys() -> List[ordering.KeyPart] {
  []
}

pure compare_keys(left: List[value.Value], right: List[value.Value], keys: List[ordering.KeyPart]) -> Int {
  match ordering.compare_index(left, right, keys, keys.len()) {
    Ok(order) => order
    Err(_) => 999
  }
}

pure same_value(left: value.Value, right: value.Value) -> Bool {
  match left {
    value.SqlNull => {
      match right {
        value.SqlNull => true
        else => false
      }
    }
    value.SqlInt(left_int) => {
      match right {
        value.SqlInt(right_int) => left_int == right_int
        else => false
      }
    }
    value.SqlReal(left_real) => {
      match right {
        value.SqlReal(right_real) => left_real == right_real
        else => false
      }
    }
    value.SqlText(left_text) => {
      match right {
        value.SqlText(right_text) => left_text == right_text
        else => false
      }
    }
    value.SqlBlob(left_blob) => {
      match right {
        value.SqlBlob(right_blob) => left_blob == right_blob
        else => false
      }
    }
  }
}

pure same_values(left: List[value.Value], right: List[value.Value]) -> Bool {
  if left.len() != right.len() {
    return false
  }
  for i in range(left.len()) {
    if !same_value(left[i], right[i]) {
      return false
    }
  }
  true
}

pure upsert_entry(entries: List[Entry], key: List[value.Value], record_values: List[value.Value], keys: List[ordering.KeyPart]) -> List[Entry] {
  var out: List[Entry] = []
  var done = false
  for entry in entries {
    if done {
      out += [entry]
    } else {
      let order = compare_keys(entry.key, key, keys)
      if order == 0 {
        out += [Entry(key: key, record: record_values)]
        done = true
      } else if order > 0 {
        out += [Entry(key: key, record: record_values)]
        out += [entry]
        done = true
      } else {
        out += [entry]
      }
    }
  }
  if !done {
    out += [Entry(key: key, record: record_values)]
  }
  out
}

pure remove_key(entries: List[Entry], key: List[value.Value], keys: List[ordering.KeyPart]) -> List[Entry] {
  var out: List[Entry] = []
  for entry in entries {
    if compare_keys(entry.key, key, keys) != 0 {
      out += [entry]
    }
  }
  out
}

pure find_entry(entries: List[Entry], key: List[value.Value], keys: List[ordering.KeyPart]) -> Entry? {
  for entry in entries {
    if compare_keys(entry.key, key, keys) == 0 {
      return entry
    }
  }
  null
}

pure next_entry(entries: List[Entry], key: List[value.Value], keys: List[ordering.KeyPart]) -> Entry? {
  for entry in entries {
    if compare_keys(entry.key, key, keys) >= 0 {
      return entry
    }
  }
  null
}

pure entry_keys(entries: List[Entry]) -> List[List[value.Value]] {
  var out: List[List[value.Value]] = []
  for entry in entries {
    out += [entry.key]
  }
  out
}

pure int_entry(k: Int, payload: Bytes) -> Entry {
  Entry(key: [value.SqlInt(k)], record: [value.SqlInt(k), value.SqlBlob(payload)])
}

pure text_entry(s: Str, k: Int, payload: Bytes) -> Entry {
  Entry(key: [value.SqlText(bytes.from_text(s)), value.SqlInt(k)], record: [value.SqlText(bytes.from_text(s)), value.SqlInt(k), value.SqlBlob(payload)])
}

pure secondary_entry(a: Int, b: Str, rowid: Int) -> Entry {
  let text = bytes.from_text(b)
  Entry(key: [value.SqlInt(a), value.SqlText(text), value.SqlInt(rowid)], record: [value.SqlInt(a), value.SqlText(text), value.SqlInt(rowid)])
}

proc require_entries(actual: List[Entry], expected: List[Entry], label: Str) -> Result[Unit] {
  if actual.len() != expected.len() {
    return Err(failure.DbError.Misuse(message: f"{label}: entry count {actual.len()} does not match {expected.len()}"))
  }
  for i in range(expected.len()) {
    if !same_values(actual[i].key, expected[i].key) {
      return Err(failure.DbError.Misuse(message: f"{label}: entry {i} key does not match"))
    }
    if !same_values(actual[i].record, expected[i].record) {
      return Err(failure.DbError.Misuse(message: f"{label}: entry {i} record does not match"))
    }
  }
  Ok(())
}

proc scan_entries(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], direction: tree.Direction, max_payload: Int) -> Result[List[Entry]] {
  var out: List[Entry] = []
  for row in index.scan(snapshot, root, keys, direction, max_payload) {
    if row.values.len() < keys.len() {
      return Err(failure.DbError.Corrupt(page: root, message: "index scan returned a record shorter than the key parts"))
    }
    var key: List[value.Value] = []
    for i in range(keys.len()) {
      key += [row.values[i]]
    }
    out += [Entry(key: key, record: row.values)]
  }
  Ok(out)
}

proc compare_records(left: List[value.Value], right: List[value.Value], keys: List[ordering.KeyPart], page_number: Int) -> Result[Int, failure.DbError] {
  if left.len() < keys.len() or right.len() < keys.len() {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"index record has fewer values than {keys.len()} key parts"))
  }
  match ordering.compare_index(left, right, keys, keys.len()) {
    Ok(order) => Ok(order)
    Err(_) => Err(failure.DbError.Corrupt(page: page_number, message: "index records do not match the key parts"))
  }
}

proc check_index_payload(snapshot: cpage.Snapshot, frame_page: Int, payload_size: Int, local_payload: Bytes, overflow_page: Int?, keys: List[ordering.KeyPart]) -> Result[CheckedCell, failure.DbError] {
  let usable = snapshot.format.usable_size
  let local_len = pagecodec.index_local_length(usable, payload_size)?
  if local_payload.len() != local_len {
    return Err(failure.DbError.Corrupt(page: frame_page, message: "index local payload length does not match payload size"))
  }
  var parts: List[Bytes] = [local_payload]
  var overflow_pages: List[Int] = []
  let capacity = usable - 4
  if overflow_page != null {
    if local_len >= payload_size {
      return Err(failure.DbError.Corrupt(page: frame_page, message: "index cell has an overflow page for a local payload"))
    }
    var assembled = local_payload.len()
    var next = overflow_page ?? 0
    var seen_locally: Map[Bool] = {}
    while assembled < payload_size {
      if next < 2 or next > snapshot.page_count {
        return Err(failure.DbError.Corrupt(page: next, message: f"overflow page {next} is outside the database"))
      }
      if pagecodec.is_lock_byte_page(next, snapshot.format.page_size) {
        return Err(failure.DbError.Corrupt(page: next, message: "overflow chain enters the lock-byte page"))
      }
      let local_key = f"{next}"
      if seen_locally.get(local_key) is Ok(_) {
        return Err(failure.DbError.Corrupt(page: next, message: f"overflow chain revisits page {next}"))
      }
      seen_locally[local_key] = true
      overflow_pages += [next]
      let over_image = source.read_page(snapshot, next)?
      let over = pagecodec.decode_overflow_page(over_image, next, usable)?
      let remaining = payload_size - assembled
      if over.data.len() < remaining {
        if over.data.len() != capacity {
          return Err(failure.DbError.Corrupt(page: next, message: "overflow page holds fewer bytes than its capacity before the last page"))
        }
        parts += [over.data]
        assembled += over.data.len()
        next = over.next_page
        if next == 0 and assembled < payload_size {
          return Err(failure.DbError.Corrupt(page: overlap_or_self(next, overflow_pages, frame_page), message: "overflow chain ends before the declared payload size"))
        }
      } else {
        parts += [over.data[..remaining]]
        assembled = payload_size
        if over.next_page != 0 {
          return Err(failure.DbError.Corrupt(page: next, message: "overflow chain has pages past the declared payload size"))
        }
      }
    }
  } else {
    if local_len < payload_size {
      return Err(failure.DbError.Corrupt(page: frame_page, message: "payload needs an overflow page but the cell has none"))
    }
    if local_payload.len() != payload_size {
      return Err(failure.DbError.Corrupt(page: frame_page, message: "index payload size does not match the local payload"))
    }
  }
  let full = bytes.concat(parts)
  match record.decode(full) {
    Ok(values) => {
      if values.len() < keys.len() {
        return Err(failure.DbError.Corrupt(page: frame_page, message: f"index record has {values.len()} values, fewer than {keys.len()} key parts"))
      }
      Ok(CheckedCell(values: values, overflow_pages: overflow_pages))
    }
    Err(failure.DbError.Corrupt {message, ..}) => Err(failure.DbError.Corrupt(page: frame_page, message: message))
    Err(_) => Err(failure.DbError.Corrupt(page: frame_page, message: "index record is malformed"))
  }
}

pure overlap_or_self(next: Int, pages: List[Int], frame_page: Int) -> Int {
  if pages.len() > 0 { pages[pages.len() - 1] } else { frame_page }
}

proc validate_page_records(records: List[List[value.Value]], keys: List[ordering.KeyPart], frame: Frame) -> Result[Unit, failure.DbError] {
  for i in range(records.len()) {
    if i > 0 {
      let order = compare_records(records[i - 1], records[i], keys, frame.page)?
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: frame.page, message: "index keys are not strictly increasing"))
      }
    }
  }
  if records.len() > 0 {
    if frame.has_lo {
      let order = compare_records(records[0], frame.lo, keys, frame.page)?
      if order <= 0 {
        return Err(failure.DbError.Corrupt(page: frame.page, message: "index keys are at or below the parent lower bound"))
      }
    }
    if frame.has_hi {
      let order = compare_records(records[records.len() - 1], frame.hi, keys, frame.page)?
      if order >= 0 {
        return Err(failure.DbError.Corrupt(page: frame.page, message: "index keys are at or above the parent upper bound"))
      }
    }
  }
  Ok(())
}

proc walk_tree(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], strict_pages: Bool) -> Result[WalkStats] {
  let usable = snapshot.format.usable_size
  let page_count = snapshot.page_count
  let page_size = snapshot.format.page_size
  var seen: Map[Bool] = {}
  if root != 1 {
    if page_count < 1 {
      return Err(failure.DbError.Corrupt(page: 1, message: "snapshot has no page 1"))
    }
    seen["1"] = true
  }
  var stack: List[Frame] = [Frame(page: root, depth: 1, has_lo: false, lo: no_values(), has_hi: false, hi: no_values())]
  var rows = 0
  var max_depth = 0
  var tree_pages = 0
  var interior_entries = 0
  var leaf_depth = 0
  while stack.len() > 0 {
    let frame = stack[stack.len() - 1]
    stack = stack[..stack.len() - 1]
    if frame.depth > tree.max_depth() {
      return Err(failure.DbError.Corrupt(page: frame.page, message: f"index tree depth exceeds {tree.max_depth()}"))
    }
    if frame.page < 1 or frame.page > page_count {
      return Err(failure.DbError.Corrupt(page: frame.page, message: f"page {frame.page} is outside 1..{page_count}"))
    }
    if frame.depth > 1 and frame.page == 1 {
      return Err(failure.DbError.Corrupt(page: frame.page, message: "index tree child points at page 1"))
    }
    if pagecodec.is_lock_byte_page(frame.page, page_size) {
      return Err(failure.DbError.Corrupt(page: frame.page, message: "tree reaches the lock-byte page"))
    }
    let key = f"{frame.page}"
    if seen.get(key) is Ok(_) {
      return Err(failure.DbError.Corrupt(page: frame.page, message: f"page {frame.page} is reached more than once"))
    }
    seen[key] = true
    tree_pages += 1
    if frame.depth > max_depth {
      max_depth = frame.depth
    }
    let image = source.read_page(snapshot, frame.page)?
    let decoded = pagecodec.decode(image, frame.page, usable)?
    match decoded.kind {
      pagecodec.LeafIndex => {
        if frame.has_lo or frame.has_hi {
          if decoded.cells.len() == 0 {
            return Err(failure.DbError.Corrupt(page: frame.page, message: "empty index leaf is not the root"))
          }
        }
        if leaf_depth == 0 {
          leaf_depth = frame.depth
        } else if leaf_depth != frame.depth {
          return Err(failure.DbError.Corrupt(page: frame.page, message: "index leaves are at different depths"))
        }
        var records: List[List[value.Value]] = []
        for cell in decoded.cells {
          match cell {
            pagecodec.IndexLeaf(c) => {
              let checked = check_index_payload(snapshot, frame.page, c.payload_size, c.local_payload, c.overflow_page, keys)?
              for over in checked.overflow_pages {
                let over_key = f"{over}"
                if seen.get(over_key) is Ok(_) {
                  return Err(failure.DbError.Corrupt(page: over, message: f"page {over} is reached more than once"))
                }
                seen[over_key] = true
                tree_pages += 1
              }
              records += [checked.values]
            }
            else => return Err(failure.DbError.Corrupt(page: frame.page, message: "non-leaf-index cell on an index leaf page"))
          }
        }
        validate_page_records(records, keys, frame)?
        rows += records.len()
      }
      pagecodec.InteriorIndex => {
        let n = decoded.cells.len()
        let right = decoded.right_child ?? 0
        if right <= 0 {
          return Err(failure.DbError.Corrupt(page: frame.page, message: "interior index page has no right child"))
        }
        var records: List[List[value.Value]] = []
        var children: List[Int] = []
        for cell in decoded.cells {
          match cell {
            pagecodec.IndexInterior(c) => {
              let checked = check_index_payload(snapshot, frame.page, c.payload_size, c.local_payload, c.overflow_page, keys)?
              for over in checked.overflow_pages {
                let over_key = f"{over}"
                if seen.get(over_key) is Ok(_) {
                  return Err(failure.DbError.Corrupt(page: over, message: f"page {over} is reached more than once"))
                }
                seen[over_key] = true
                tree_pages += 1
              }
              records += [checked.values]
              children += [c.left_child]
            }
            else => return Err(failure.DbError.Corrupt(page: frame.page, message: "non-interior-index cell on an index interior page"))
          }
        }
        if n > 0 {
          validate_page_records(records, keys, frame)?
        }
        rows += n
        interior_entries += n
        children += [right]
        var i = children.len()
        while i > 0 {
          i -= 1
          let child_has_lo = if i > 0 { true } else { frame.has_lo }
          let child_lo = if i > 0 { records[i - 1] } else { frame.lo }
          let child_has_hi = if i < n { true } else { frame.has_hi }
          let child_hi = if i < n { records[i] } else { frame.hi }
          stack += [Frame(page: children[i], depth: frame.depth + 1, has_lo: child_has_lo, lo: child_lo, has_hi: child_has_hi, hi: child_hi)]
        }
      }
      else => return Err(failure.DbError.Corrupt(page: frame.page, message: f"page {frame.page} is not an index b-tree page"))
    }
  }
  let db_header = space.read_header(snapshot)?
  if db_header.page_count != page_count {
    return Err(failure.DbError.Corrupt(page: 1, message: f"header page count {db_header.page_count} does not match snapshot page count {page_count}"))
  }
  var free_count = 0
  var trunk = db_header.freelist_trunk
  var steps = 0
  while trunk != 0 {
    steps += 1
    if steps > page_count {
      return Err(failure.DbError.Corrupt(page: trunk, message: "freelist trunk chain cycles"))
    }
    if trunk < 2 or trunk > page_count or pagecodec.is_lock_byte_page(trunk, page_size) {
      return Err(failure.DbError.Corrupt(page: trunk, message: f"freelist trunk {trunk} is not an allocatable page"))
    }
    let trunk_key = f"{trunk}"
    if seen.get(trunk_key) is Ok(_) {
      return Err(failure.DbError.Corrupt(page: trunk, message: f"page {trunk} is on the freelist and is already used or listed"))
    }
    seen[trunk_key] = true
    free_count += 1
    let trunk_image = source.read_page(snapshot, trunk)?
    let trunk_data = pagecodec.decode_freelist_trunk(trunk_image, trunk, usable)?
    for leaf in trunk_data.leaves {
      if leaf < 2 or leaf > page_count or pagecodec.is_lock_byte_page(leaf, page_size) {
        return Err(failure.DbError.Corrupt(page: leaf, message: f"freelist leaf {leaf} is not an allocatable page"))
      }
      let leaf_key = f"{leaf}"
      if seen.get(leaf_key) is Ok(_) {
        return Err(failure.DbError.Corrupt(page: leaf, message: f"page {leaf} is on the freelist and is already used or listed"))
      }
      seen[leaf_key] = true
      free_count += 1
    }
    trunk = trunk_data.next_trunk
  }
  if free_count != db_header.freelist_pages {
    return Err(failure.DbError.Corrupt(page: 1, message: f"freelist walk found {free_count} pages, header says {db_header.freelist_pages}"))
  }
  if strict_pages and seen.len() != page_count {
    return Err(failure.DbError.Corrupt(page: 1, message: f"page accounting marked {seen.len()} pages, snapshot has {page_count}"))
  }
  Ok(WalkStats(pages: tree_pages, rows: rows, max_depth: max_depth, interior_entries: interior_entries))
}

pure int_cell(cell: Union[Int, Float, Str, Bytes]?) -> Int? {
  let any: Any = cell
  if any is Int {
    let value: Int = any
    return value
  }
  null
}

pure blob_cell(cell: Union[Int, Float, Str, Bytes]?) -> Bytes? {
  let any: Any = cell
  if any is Bytes {
    let value: Bytes = any
    return value
  }
  null
}

pure cell_text(cell: Union[Int, Float, Str, Bytes]?) -> Str? {
  let any: Any = cell
  if any is Str {
    let value: Str = any
    return value
  }
  null
}

proc joined(lines: List[Str]) -> Str {
  var text = ""
  for line in lines {
    if text.byte_len() > 0 {
      text = text + "; "
    }
    text = text + line
  }
  text
}

proc integrity_lines(path: Path) -> Result[List[Str]] {
  let db = sqlite.open(path)?
  let answer = db.query("PRAGMA integrity_check")
  db.close()
  let result = answer?
  var lines: List[Str] = []
  for row in result.rows {
    let text = cell_text(row[0])
    if text != null {
      lines += [text ?? ""]
    }
  }
  Ok(lines)
}

pure clean_without_schema(lines: List[Str]) -> Bool {
  if lines.len() == 0 { return false }
  if lines.len() == 1 and lines[0] == "ok" { return true }
  for line in lines {
    if line == "ok" { return false }
    if line.find("never used") == null { return false }
  }
  true
}

proc materialize(snapshot: cpage.Snapshot, path: Path) -> Result[Unit] {
  var parts: List[Bytes] = []
  for number in range(1, snapshot.page_count + 1) {
    parts += [source.read_page(snapshot, number)?]
  }
  match path.write(bytes.concat(parts)) {
    Ok(_) => Ok(())
    Err(error) => Err(failure.DbError.Io(operation: "write database", message: error.message))
  }
}

proc sqlite_rows_int(path: Path) -> Result[List[Entry]] {
  let db = sqlite.open(path)?
  let answer = db.query("SELECT k, v FROM t ORDER BY k")
  db.close()
  let result = answer?
  var out: List[Entry] = []
  for row in result.rows {
    let k_value = int_cell(row[0])
    if k_value == null {
      return Err(failure.DbError.Misuse(message: "SQLite k column is not an integer"))
    }
    let v_value = blob_cell(row[1])
    if v_value == null {
      return Err(failure.DbError.Misuse(message: "SQLite v column is not a blob"))
    }
    out += [int_entry(k_value ?? 0, v_value ?? bytes.from_text(""))]
  }
  Ok(out)
}

proc sqlite_rows_composite(path: Path) -> Result[List[Entry]] {
  let db = sqlite.open(path)?
  let answer = db.query("SELECT s, k, v FROM t ORDER BY s COLLATE NOCASE DESC, k ASC")
  db.close()
  let result = answer?
  var out: List[Entry] = []
  for row in result.rows {
    let s_text = cell_text(row[0])
    if s_text == null {
      return Err(failure.DbError.Misuse(message: "SQLite s column is not text"))
    }
    let k_value = int_cell(row[1])
    if k_value == null {
      return Err(failure.DbError.Misuse(message: "SQLite k column is not an integer"))
    }
    let v_value = blob_cell(row[2])
    if v_value == null {
      return Err(failure.DbError.Misuse(message: "SQLite v column is not a blob"))
    }
    out += [text_entry(s_text ?? "", k_value ?? 0, v_value ?? bytes.from_text(""))]
  }
  Ok(out)
}

proc sqlite_rows_secondary(path: Path) -> Result[List[Entry]] {
  let db = sqlite.open(path)?
  let answer = db.query("SELECT a, b, rowid FROM t INDEXED BY ix ORDER BY a DESC, b COLLATE NOCASE ASC, rowid ASC")
  db.close()
  let result = answer?
  var out: List[Entry] = []
  for row in result.rows {
    let a_value = int_cell(row[0])
    if a_value == null {
      return Err(failure.DbError.Misuse(message: "SQLite a column is not an integer"))
    }
    let b_text = cell_text(row[1])
    if b_text == null {
      return Err(failure.DbError.Misuse(message: "SQLite b column is not text"))
    }
    let rid = int_cell(row[2])
    if rid == null {
      return Err(failure.DbError.Misuse(message: "SQLite rowid is not an integer"))
    }
    out += [secondary_entry(a_value ?? 0, b_text ?? "", rid ?? 0)]
  }
  Ok(out)
}

proc verify_records(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], entries: List[Entry], label: Str, strict_pages: Bool) -> Result[WalkStats] {
  let stats = walk_tree(snapshot, root, keys, strict_pages)?
  if stats.rows != entries.len() {
    return Err(failure.DbError.Misuse(message: f"{label}: tree holds {stats.rows} entries, expected {entries.len()}"))
  }
  let forward = scan_entries(snapshot, root, keys, tree.Forward, 1000000)?
  require_entries(forward, entries, f"{label} forward scan")?
  let backward = scan_entries(snapshot, root, keys, tree.Backward, 1000000)?
  var reversed: List[Entry] = []
  var i = entries.len()
  while i > 0 {
    i -= 1
    reversed += [entries[i]]
  }
  require_entries(backward, reversed, f"{label} backward scan")?
  Ok(stats)
}

proc require_integrity_ok(path: Path, label: Str) -> Result[Unit] {
  let lines = integrity_lines(path)?
  if lines.len() != 1 or lines[0] != "ok" {
    return Err(failure.DbError.Misuse(message: f"{label}: integrity_check reported {joined(lines)}"))
  }
  Ok(())
}

proc verify_plain(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], entries: List[Entry], out_path: Path, label: Str) -> Result[WalkStats] {
  let stats = verify_records(snapshot, root, keys, entries, label, true)?
  materialize(snapshot, out_path)?
  let lines = integrity_lines(out_path)?
  if !clean_without_schema(lines) {
    return Err(failure.DbError.Misuse(message: f"{label}: integrity_check reported {joined(lines)}"))
  }
  Ok(stats)
}

proc verify_int(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], entries: List[Entry], out_path: Path, label: Str) -> Result[WalkStats] {
  let stats = verify_records(snapshot, root, keys, entries, label, true)?
  materialize(snapshot, out_path)?
  require_integrity_ok(out_path, label)?
  let oracle = sqlite_rows_int(out_path)?
  require_entries(oracle, entries, f"{label} SQLite rows")?
  Ok(stats)
}

proc verify_composite(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], entries: List[Entry], out_path: Path, label: Str) -> Result[WalkStats] {
  let stats = verify_records(snapshot, root, keys, entries, label, true)?
  materialize(snapshot, out_path)?
  require_integrity_ok(out_path, label)?
  let oracle = sqlite_rows_composite(out_path)?
  require_entries(oracle, entries, f"{label} SQLite rows")?
  Ok(stats)
}

proc verify_secondary(snapshot: cpage.Snapshot, root: Int, keys: List[ordering.KeyPart], entries: List[Entry], out_path: Path, label: Str) -> Result[WalkStats] {
  let stats = verify_records(snapshot, root, keys, entries, label, false)?
  materialize(snapshot, out_path)?
  require_integrity_ok(out_path, label)?
  let oracle = sqlite_rows_secondary(out_path)?
  require_entries(oracle, entries, f"{label} SQLite index scan")?
  Ok(stats)
}

proc check_basic(dir: Path) -> Result[Int] {
  var checks = 0
  let path = dir / "index_basic.db"
  let limits = lim(1000)
  let keys = int_keys()
  let base_db = space.new_database(512)?
  let fresh = space.open(base_db)?
  let created = index_write.create_root(fresh, limits)?
  assert created.page == 2, f"create_root allocates page 2, got {created.page}"
  var snapshot = created.snapshot
  let header0 = space.read_header(snapshot)?
  assert header0.page_count == 2 and header0.freelist_pages == 0, "create_root grows the database to two pages with no freelist"
  var entries: List[Entry] = []
  let _ = verify_plain(snapshot, 2, keys, entries, path, "empty root")?
  checks += 1
  let min_key = -9223372036854775807 - 1
  let max_key = 9223372036854775807
  var seed = 1234
  for k in [5, -1, max_key, min_key, 0, 100, 17] {
    seed = advance(seed)
    let payload = make_payload(1 + seed % 9, seed)?
    let entry = int_entry(k, payload)
    snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
    entries = upsert_entry(entries, entry.key, entry.record, keys)
  }
  let _ = verify_plain(snapshot, 2, keys, entries, path, "basic inserts")?
  checks += 1
  for k in [min_key, -1, 0, 5, 17, 100, max_key] {
    let found = index.seek(snapshot, 2, keys, [value.SqlInt(k)], 1000000)?
    assert found != null, f"seek finds {k}"
    let row = found ?? index.KeyRecord(values: no_values())
    let expected = find_entry(entries, [value.SqlInt(k)], keys)
    assert expected != null, f"the map holds {k}"
    let item = expected ?? int_entry(0, bytes.from_text(""))
    assert same_values(row.values, item.record), f"seek returns the record for {k}"
  }
  for missing in [-1000, 1, 6, 99, 1000] {
    let found = index.seek(snapshot, 2, keys, [value.SqlInt(missing)], 1000000)?
    let want = next_entry(entries, [value.SqlInt(missing)], keys)
    if want == null {
      assert found == null, f"seek misses {missing}"
    } else {
      assert found != null, f"seek reaches the successor of {missing}"
      let row = found ?? index.KeyRecord(values: no_values())
      let item = want ?? int_entry(0, bytes.from_text(""))
      assert same_values(row.values, item.record), f"seek returns the successor of {missing}"
    }
  }
  checks += 1
  seed = advance(seed)
  let replaced = make_payload(60, seed)?
  let replacement = int_entry(5, replaced)
  snapshot = index_write.insert(snapshot, 2, keys, replacement.record, limits)?
  entries = upsert_entry(entries, replacement.key, replacement.record, keys)
  let _ = verify_plain(snapshot, 2, keys, entries, path, "basic replace")?
  checks += 1
  seed = advance(seed)
  let big_payload = make_payload(900, seed)?
  let big_entry = int_entry(-1, big_payload)
  snapshot = index_write.insert(snapshot, 2, keys, big_entry.record, limits)?
  entries = upsert_entry(entries, big_entry.key, big_entry.record, keys)
  let after_big = space.read_header(snapshot)?
  assert after_big.page_count > 2, "an overflowing record allocates overflow pages"
  let _ = verify_plain(snapshot, 2, keys, entries, path, "basic overflow")?
  checks += 1
  seed = advance(seed)
  let small_payload = make_payload(5, seed)?
  let small_entry = int_entry(-1, small_payload)
  snapshot = index_write.insert(snapshot, 2, keys, small_entry.record, limits)?
  entries = upsert_entry(entries, small_entry.key, small_entry.record, keys)
  let after_small = space.read_header(snapshot)?
  assert after_small.freelist_pages > 0, "replacing an overflowing entry frees its overflow chain onto the freelist"
  let _ = verify_plain(snapshot, 2, keys, entries, path, "basic overflow freed")?
  checks += 1
  let before_mismatch = space.read_header(snapshot)?
  assert index_write.insert(snapshot, 2, no_keys(), [value.SqlInt(1)], limits) is Err(failure.DbError.Mismatch {..}), "insert refuses an empty key list"
  assert index_write.delete(snapshot, 2, no_keys(), [value.SqlInt(1)], limits) is Err(failure.DbError.Mismatch {..}), "delete refuses an empty key list"
  assert index_write.insert(snapshot, 2, composite_keys(), [value.SqlInt(1)], limits) is Err(failure.DbError.Mismatch {..}), "insert refuses fewer values than key parts"
  assert index_write.delete(snapshot, 2, composite_keys(), [value.SqlInt(1)], limits) is Err(failure.DbError.Mismatch {..}), "delete refuses fewer values than key parts"
  let after_mismatch = space.read_header(snapshot)?
  assert after_mismatch.change_counter == before_mismatch.change_counter and after_mismatch.page_count == before_mismatch.page_count, "mismatched arguments do not write"
  checks += 1
  let before_absent = space.read_header(snapshot)?
  let unchanged = index_write.delete(snapshot, 2, keys, [value.SqlInt(424242)], limits)?
  let after_absent = space.read_header(unchanged)?
  assert after_absent.change_counter == before_absent.change_counter and after_absent.page_count == before_absent.page_count and after_absent.freelist_pages == before_absent.freelist_pages, "deleting an absent key does not write"
  snapshot = unchanged
  let _ = verify_plain(snapshot, 2, keys, entries, path, "basic absent delete")?
  checks += 1
  for key in entry_keys(entries) {
    snapshot = index_write.delete(snapshot, 2, keys, key, limits)?
    entries = remove_key(entries, key, keys)
  }
  assert entries.len() == 0, "every entry was deleted"
  let final_header = space.read_header(snapshot)?
  assert final_header.freelist_pages == snapshot.page_count - 2, f"deleting every entry leaves only the root: {final_header.freelist_pages} free of {snapshot.page_count} pages"
  let _ = verify_plain(snapshot, 2, keys, entries, path, "basic emptied")?
  checks += 1
  snapshot = index_write.clear(snapshot, 2, limits)?
  let _ = verify_plain(snapshot, 2, keys, entries, path, "basic clear empty")?
  checks += 1
  Ok(checks)
}

proc check_split_and_clear(dir: Path) -> Result[Int] {
  var checks = 0
  let limits = lim(100000)
  let keys = int_keys()
  let path = dir / "index_split.db"
  let base_db = space.new_database(512)?
  let fresh = space.open(base_db)?
  let created = index_write.create_root(fresh, limits)?
  var snapshot = created.snapshot
  var entries: List[Entry] = []
  let count = 1400
  for i in range(count) {
    let k = i * 2 - 700
    let payload = make_payload(30, i * 13 + 7)?
    let entry = int_entry(k, payload)
    snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
    entries = upsert_entry(entries, entry.key, entry.record, keys)
  }
  let stats = verify_plain(snapshot, 2, keys, entries, path, "split ascending")?
  assert snapshot.page_count > 50, f"1400 entries spread over many pages, got {snapshot.page_count}"
  assert stats.max_depth >= 3, f"1400 small entries at 512 bytes reach depth 3, got {stats.max_depth}"
  assert stats.interior_entries > 0, "the split tree stores entries on interior pages"
  checks += 1
  for key in entry_keys(entries) {
    match key[0] {
      value.SqlInt(k) => {
        if k % 4 == 0 {
          snapshot = index_write.delete(snapshot, 2, keys, key, limits)?
          entries = remove_key(entries, key, keys)
        }
      }
      else => {}
    }
  }
  let after_deletes = verify_plain(snapshot, 2, keys, entries, path, "split deletes")?
  assert after_deletes.interior_entries > 0, "deletes keep entries on interior pages"
  checks += 1
  snapshot = index_write.clear(snapshot, 2, limits)?
  entries = []
  let cleared = space.read_header(snapshot)?
  assert cleared.freelist_pages == snapshot.page_count - 2, f"clear frees every page but the root: {cleared.freelist_pages} free of {snapshot.page_count} pages"
  let _ = verify_plain(snapshot, 2, keys, entries, path, "split cleared")?
  checks += 1
  let pages_before = snapshot.page_count
  for i in range(60) {
    let k = 10000 + i * 3
    let payload = make_payload(20, i * 29 + 3)?
    let entry = int_entry(k, payload)
    snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
    entries = upsert_entry(entries, entry.key, entry.record, keys)
  }
  assert snapshot.page_count == pages_before, f"reinserting after clear reuses the freelist without growing: {snapshot.page_count} vs {pages_before}"
  let _ = verify_plain(snapshot, 2, keys, entries, path, "split reinserted")?
  checks += 1
  let fresh_path = dir / "index_descending.db"
  let base_db2 = space.new_database(4096)?
  let fresh2 = space.open(base_db2)?
  let created2 = index_write.create_root(fresh2, limits)?
  var descending = created2.snapshot
  var desc_entries: List[Entry] = []
  for i in range(500) {
    let k = 1000 - i * 3
    let payload = make_payload(100, i * 17 + 5)?
    let entry = int_entry(k, payload)
    descending = index_write.insert(descending, 2, keys, entry.record, limits)?
    desc_entries = upsert_entry(desc_entries, entry.key, entry.record, keys)
  }
  let _ = verify_plain(descending, 2, keys, desc_entries, fresh_path, "descending 4096")?
  checks += 1
  descending = index_write.clear(descending, 2, limits)?
  desc_entries = []
  let _ = verify_plain(descending, 2, keys, desc_entries, fresh_path, "descending cleared")?
  checks += 1
  Ok(checks)
}

proc choose_name(seed: Int) -> Str {
  let names = ["Apple", "apple", "APPLE", "Banana", "banana", "cherry", "Date", "elder"]
  names[seed % names.len()]
}

proc check_ordering(dir: Path) -> Result[Int] {
  var checks = 0
  let limits = lim(100000)
  let keys = composite_keys()
  let path = dir / "index_ordering.db"
  let base_db = space.new_database(512)?
  let fresh = space.open(base_db)?
  let created = index_write.create_root(fresh, limits)?
  var snapshot = created.snapshot
  var entries: List[Entry] = []
  let collision_a = text_entry("Apple", 3, make_payload(12, 1)?)
  snapshot = index_write.insert(snapshot, 2, keys, collision_a.record, limits)?
  entries = upsert_entry(entries, collision_a.key, collision_a.record, keys)
  let collision_b = text_entry("apple", 3, make_payload(19, 2)?)
  snapshot = index_write.insert(snapshot, 2, keys, collision_b.record, limits)?
  entries = upsert_entry(entries, collision_b.key, collision_b.record, keys)
  assert entries.len() == 1, "a NOCASE-equal key replaces the existing entry"
  var seed = 777
  for i in range(650) {
    seed = advance(seed)
    let name = choose_name(seed)
    seed = advance(seed)
    let k = (seed % 90) - 45
    seed = advance(seed)
    let bucket = seed % 10
    let usable = snapshot.format.usable_size
    let length = if bucket < 5 {
      1 + (seed / 10) % 60
    } else if bucket < 8 {
      1 + (seed / 10) % (usable / 2)
    } else {
      usable + (seed / 10) % (usable / 2)
    }
    let entry = text_entry(name, k, make_payload(length, seed)?)
    snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
    entries = upsert_entry(entries, entry.key, entry.record, keys)
  }
  let stats = verify_plain(snapshot, 2, keys, entries, path, "ordering inserts")?
  assert stats.interior_entries > 0, "the ordering tree stores entries on interior pages"
  checks += 1
  var j = 0
  for key in entry_keys(entries) {
    if j % 3 == 0 {
      snapshot = index_write.delete(snapshot, 2, keys, key, limits)?
      entries = remove_key(entries, key, keys)
    }
    j += 1
  }
  let _ = verify_plain(snapshot, 2, keys, entries, path, "ordering deletes")?
  checks += 1
  snapshot = index_write.clear(snapshot, 2, limits)?
  entries = []
  let _ = verify_plain(snapshot, 2, keys, entries, path, "ordering cleared")?
  checks += 1
  Ok(checks)
}

proc check_secondary(dir: Path) -> Result[Int] {
  var checks = 0
  let base_path = dir / "index_secondary_base.db"
  let out_path = dir / "index_secondary_out.db"
  let limits = lim(100000)
  let keys = secondary_keys()
  var rows: List[Entry] = []
  {
    let db = sqlite.open(base_path)?
    let _ = db.execute("PRAGMA page_size=512")?
    let _ = db.execute("CREATE TABLE t(a INTEGER, b TEXT, c BLOB)")?
    let _ = db.execute("CREATE INDEX ix ON t(a DESC, b COLLATE NOCASE ASC)")?
    let names = ["Apple", "apple", "Banana", "cherry", "Date", "elder"]
    for i in range(64) {
      let a = (i % 9) * 3 - 10
      let name = names[(i * 5 + i / 3) % names.len()]
      let _ = db.execute(f"INSERT INTO t(a, b, c) VALUES ({a}, '{name}', x'0102')")?
    }
    let root_answer = db.query("SELECT rootpage FROM sqlite_master WHERE name='ix'")
    let row_answer = db.query("SELECT a, b, rowid FROM t")
    db.close()
    let root_result = root_answer?
    assert root_result.rows.len() == 1, "the index has one schema row"
    let root_cell = root_result.rows[0][0]
    let any_root: Any = root_cell
    var root_page = 0
    if any_root is Int {
      let number: Int = any_root
      root_page = number
    }
    assert root_page == 3, f"CREATE INDEX allocates root page 3, got {root_page}"
    let row_result = row_answer?
    for row in row_result.rows {
      let a_value = int_cell(row[0]) ?? 0
      let b_text = cell_text(row[1]) ?? ""
      let rid = int_cell(row[2]) ?? 0
      rows += [secondary_entry(a_value, b_text, rid)]
    }
  }
  var expected: List[Entry] = []
  for entry in rows {
    expected = upsert_entry(expected, entry.key, entry.record, keys)
  }
  assert expected.len() == rows.len(), "the index rows have distinct keys"
  var snapshot = space.open(source.open_quiescent(base_path)?)?
  snapshot = index_write.clear(snapshot, 3, limits)?
  for entry in expected {
    snapshot = index_write.insert(snapshot, 3, keys, entry.record, limits)?
  }
  let stats = verify_secondary(snapshot, 3, keys, expected, out_path, "secondary index")?
  assert stats.interior_entries > 0, "the secondary index stores entries on interior pages"
  checks += 1
  let found = index.seek(snapshot, 3, keys, [expected[0].record[0] ?? value.SqlNull], 1000000)?
  assert found != null, "seek finds the first secondary index entry"
  let _ = verify_secondary(snapshot, 3, keys, expected, out_path, "secondary index again")?
  checks += 1
  Ok(checks)
}

proc check_oracle_int(dir: Path, page_size: Int, steps: Int, seed_start: Int) -> Result[RunStats] {
  let base_path = dir / f"index_base_{page_size}.db"
  let out_path = dir / f"index_random_{page_size}.db"
  {
    let db = sqlite.open(base_path)?
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE t(k INTEGER PRIMARY KEY, v BLOB) WITHOUT ROWID")?
    db.close()
  }
  let limits = lim(1000000)
  let keys = int_keys()
  var snapshot = space.open(source.open_quiescent(base_path)?)?
  let usable = snapshot.format.usable_size
  var entries: List[Entry] = []
  var seed = seed_start
  var ops = 0
  var checks = 0
  let specials = [-9223372036854775806, -100000, -7, -1, 0, 1, 2, 700, 100000, 9223372036854775806]
  for k in specials {
    seed = advance(seed)
    let payload = make_payload(1 + seed % 40, seed)?
    let entry = int_entry(k, payload)
    snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
    entries = upsert_entry(entries, entry.key, entry.record, keys)
    ops += 1
  }
  for step in range(steps) {
    seed = advance(seed)
    let action = seed % 10
    seed = advance(seed)
    var k = 0
    if seed % 4 == 0 {
      k = specials[(seed / 4) % specials.len()]
    } else {
      k = -200 + (seed % 600)
    }
    seed = advance(seed)
    let bucket = seed % 10
    let length = if bucket < 4 {
      1 + (seed / 10) % 48
    } else if bucket < 7 {
      1 + (seed / 10) % (usable / 2)
    } else if bucket < 9 {
      usable + (seed / 10) % (usable / 2)
    } else {
      usable * 2 + (seed / 10) % (usable / 2)
    }
    if action < 6 {
      let entry = int_entry(k, make_payload(length, seed)?)
      snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
      entries = upsert_entry(entries, entry.key, entry.record, keys)
    } else if action < 9 {
      snapshot = index_write.delete(snapshot, 2, keys, [value.SqlInt(k)], limits)?
      entries = remove_key(entries, [value.SqlInt(k)], keys)
    } else {
      seed = advance(seed)
      let other = 4000 + seed % 100
      snapshot = index_write.delete(snapshot, 2, keys, [value.SqlInt(other)], limits)?
      entries = remove_key(entries, [value.SqlInt(other)], keys)
    }
    ops += 1
    if (step + 1) % 100 == 0 or step == steps - 1 {
      let _ = verify_int(snapshot, 2, keys, entries, out_path, f"random int {page_size} step {step + 1}")?
      checks += 1
    }
  }
  snapshot = index_write.clear(snapshot, 2, limits)?
  entries = []
  let cleared_header = space.read_header(snapshot)?
  assert cleared_header.freelist_pages == snapshot.page_count - 2, "clear frees every page but the root in the SQLite database"
  let _ = verify_int(snapshot, 2, keys, entries, out_path, f"random int {page_size} cleared")?
  checks += 1
  let pages_before = snapshot.page_count
  for i in range(20) {
    seed = advance(seed)
    let entry = int_entry(i * 3 - 20, make_payload(1 + seed % 100, seed)?)
    snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
    entries = upsert_entry(entries, entry.key, entry.record, keys)
  }
  assert snapshot.page_count == pages_before, "reinserting after clear reuses the SQLite database freelist without growing"
  let _ = verify_int(snapshot, 2, keys, entries, out_path, f"random int {page_size} reinserted")?
  checks += 1
  Ok(RunStats(ops: ops, checks: checks))
}

proc check_oracle_composite(dir: Path, steps: Int, seed_start: Int) -> Result[RunStats] {
  let page_size = 512
  let base_path = dir / "index_base_composite.db"
  let out_path = dir / "index_random_composite.db"
  {
    let db = sqlite.open(base_path)?
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE t(s TEXT COLLATE NOCASE, k INTEGER, v BLOB, PRIMARY KEY(s DESC, k)) WITHOUT ROWID")?
    db.close()
  }
  let limits = lim(1000000)
  let keys = composite_keys()
  var snapshot = space.open(source.open_quiescent(base_path)?)?
  let usable = snapshot.format.usable_size
  var entries: List[Entry] = []
  var seed = seed_start
  var ops = 0
  var checks = 0
  let special_ints = [-9223372036854775806, -100000, -1, 0, 1, 700, 9223372036854775806]
  for i in range(8) {
    let name = choose_name(i)
    let k = if i % 2 == 0 { special_ints[i % special_ints.len()] } else { i * 11 - 20 }
    seed = advance(seed)
    let entry = text_entry(name, k, make_payload(1 + seed % 40, seed)?)
    snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
    entries = upsert_entry(entries, entry.key, entry.record, keys)
  }
  for step in range(steps) {
    seed = advance(seed)
    let action = seed % 10
    seed = advance(seed)
    let name = choose_name(seed)
    seed = advance(seed)
    var k = 0
    if seed % 5 == 0 {
      k = special_ints[(seed / 5) % special_ints.len()]
    } else {
      k = -30 + seed % 80
    }
    seed = advance(seed)
    let bucket = seed % 10
    let length = if bucket < 5 {
      1 + (seed / 10) % 48
    } else if bucket < 8 {
      1 + (seed / 10) % (usable / 2)
    } else {
      usable + (seed / 10) % (usable / 2)
    }
    if action < 6 {
      let entry = text_entry(name, k, make_payload(length, seed)?)
      snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
      entries = upsert_entry(entries, entry.key, entry.record, keys)
    } else if action < 9 {
      let key = [value.SqlText(bytes.from_text(name)), value.SqlInt(k)]
      snapshot = index_write.delete(snapshot, 2, keys, key, limits)?
      entries = remove_key(entries, key, keys)
    } else {
      seed = advance(seed)
      let other_name = choose_name(seed)
      seed = advance(seed)
      let other_k = 5000 + seed % 100
      let key = [value.SqlText(bytes.from_text(other_name)), value.SqlInt(other_k)]
      snapshot = index_write.delete(snapshot, 2, keys, key, limits)?
      entries = remove_key(entries, key, keys)
    }
    ops += 1
    if (step + 1) % 100 == 0 or step == steps - 1 {
      let _ = verify_composite(snapshot, 2, keys, entries, out_path, f"random composite step {step + 1}")?
      checks += 1
    }
  }
  snapshot = index_write.clear(snapshot, 2, limits)?
  entries = []
  let _ = verify_composite(snapshot, 2, keys, entries, out_path, "random composite cleared")?
  checks += 1
  let pages_before = snapshot.page_count
  for i in range(20) {
    seed = advance(seed)
    let entry = text_entry(choose_name(i), i * 7 - 15, make_payload(1 + seed % 80, seed)?)
    snapshot = index_write.insert(snapshot, 2, keys, entry.record, limits)?
    entries = upsert_entry(entries, entry.key, entry.record, keys)
  }
  assert snapshot.page_count == pages_before, "reinserting into the composite table reuses the freelist without growing"
  let _ = verify_composite(snapshot, 2, keys, entries, out_path, "random composite reinserted")?
  checks += 1
  Ok(RunStats(ops: ops, checks: checks))
}

pure patched_byte(data: Bytes, offset: Int, value: Int) -> Bytes {
  var out: List[Int] = []
  for i in range(data.len()) {
    if i == offset { out += [value] } else { out += [data.byte_at(i) ?? 0] }
  }
  octets(out)
}

proc base_overlay() -> Result[Map[Bytes]] {
  let base = space.new_database(512)?
  Ok(base.overlay)
}

pure make_snapshot(overlay: Map[Bytes], page_count: Int) -> cpage.Snapshot {
  var patched = overlay
  let first = overlay.get("1")
  match first {
    Ok(image) => {
      patched["1"] = patched_byte(patched_byte(patched_byte(patched_byte(image, 28, (page_count / 16777216) % 256), 29, (page_count / 65536) % 256), 30, (page_count / 256) % 256), 31, page_count % 256)
    },
    Err(_) => {},
  }
  cpage.Snapshot(
    path: null,
    base: cpage.Generation(change_counter: 1, page_count: page_count, wal_salt: null, wal_frame: 0),
    format: cpage.PageFormat(page_size: 512, usable_size: 512),
    page_count: page_count,
    overlay: patched,
    frames: {},
    wal_path: null,
  )
}

pure leaf_image(page_number: Int, cells: List[pagecodec.IndexLeafCell]) -> Result[Bytes] {
  var out: List[pagecodec.Cell] = []
  for cell in cells {
    out += [pagecodec.IndexLeaf(cell)]
  }
  pagecodec.encode(pagecodec.PageContent(kind: pagecodec.LeafIndex, cells: out, right_child: null), page_number, 512, 512, null)
}

pure interior_image(page_number: Int, cells: List[pagecodec.IndexInteriorCell], right: Int) -> Result[Bytes] {
  var out: List[pagecodec.Cell] = []
  for cell in cells {
    out += [pagecodec.IndexInterior(cell)]
  }
  pagecodec.encode(pagecodec.PageContent(kind: pagecodec.InteriorIndex, cells: out, right_child: right), page_number, 512, 512, null)
}

proc leaf_cell_of(values: List[value.Value]) -> Result[pagecodec.IndexLeafCell] {
  let encoded = record.encode(values)?
  Ok(pagecodec.IndexLeafCell(payload_size: encoded.len(), local_payload: encoded, overflow_page: null))
}

proc interior_cell_of(left_child: Int, values: List[value.Value]) -> Result[pagecodec.IndexInteriorCell] {
  let encoded = record.encode(values)?
  Ok(pagecodec.IndexInteriorCell(left_child: left_child, payload_size: encoded.len(), local_payload: encoded, overflow_page: null))
}

proc small_cell_leaf(k: Int, seed: Int) -> Result[pagecodec.IndexLeafCell] {
  let encoded = record.encode([value.SqlInt(k), value.SqlBlob(octets([seed % 256, (seed * 3) % 256]))])?
  Ok(pagecodec.IndexLeafCell(payload_size: encoded.len(), local_payload: encoded, overflow_page: null))
}

proc small_cell_interior(left: Int, k: Int, seed: Int) -> Result[pagecodec.IndexInteriorCell] {
  let encoded = record.encode([value.SqlInt(k), value.SqlBlob(octets([seed % 256, (seed * 3) % 256]))])?
  Ok(pagecodec.IndexInteriorCell(left_child: left, payload_size: encoded.len(), local_payload: encoded, overflow_page: null))
}

proc check_corrupt(dir: Path) -> Result[Int] {
  var checks = 0
  let limits = lim(100000)
  let keys = int_keys()
  let keys2 = composite_keys()
  let record2 = [value.SqlInt(2), value.SqlInt(9)]

  var dup_overlay = base_overlay()?
  dup_overlay["2"] = leaf_image(2, [small_cell_leaf(5, 1)?, small_cell_leaf(5, 2)?])?
  let dup = make_snapshot(dup_overlay, 2)
  assert index_write.insert(dup, 2, keys, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses duplicate leaf keys"
  assert index_write.delete(dup, 2, keys, [value.SqlInt(5)], limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses duplicate leaf keys"
  assert walk_tree(dup, 2, keys, true) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects duplicate leaf keys"
  checks += 1

  var unsorted_overlay = base_overlay()?
  unsorted_overlay["2"] = leaf_image(2, [small_cell_leaf(9, 3)?, small_cell_leaf(3, 4)?])?
  let unsorted = make_snapshot(unsorted_overlay, 2)
  assert index_write.insert(unsorted, 2, keys, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses unsorted leaf keys"
  assert index_write.delete(unsorted, 2, keys, [value.SqlInt(9)], limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses unsorted leaf keys"
  assert walk_tree(unsorted, 2, keys, true) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects unsorted leaf keys"
  checks += 1

  var interior_overlay = base_overlay()?
  interior_overlay["2"] = interior_image(2, [small_cell_interior(3, 20, 1)?, small_cell_interior(4, 10, 2)?], 5)?
  interior_overlay["3"] = leaf_image(3, [small_cell_leaf(20, 1)?])?
  interior_overlay["4"] = leaf_image(4, [small_cell_leaf(10, 2)?])?
  interior_overlay["5"] = leaf_image(5, [small_cell_leaf(30, 3)?])?
  let bad_interior = make_snapshot(interior_overlay, 5)
  assert index_write.insert(bad_interior, 2, keys, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses unsorted interior keys"
  assert index_write.delete(bad_interior, 2, keys, [value.SqlInt(20)], limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses unsorted interior keys"
  assert walk_tree(bad_interior, 2, keys, true) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects unsorted interior keys"
  checks += 1

  var empty_interior_overlay = base_overlay()?
  empty_interior_overlay["2"] = interior_image(2, [], 3)?
  empty_interior_overlay["3"] = leaf_image(3, [small_cell_leaf(5, 1)?])?
  let empty_interior = make_snapshot(empty_interior_overlay, 3)
  let empty_walk = walk_tree(empty_interior, 2, keys, true)?
  assert empty_walk.rows == 1, "a zero-cell interior index page with a right child is a valid b-tree"
  let empty_inserted = index_write.insert(empty_interior, 2, keys, record2, limits)?
  assert walk_tree(empty_inserted, 2, keys, true)?.rows == 2, "insert reaches the right child of a zero-cell interior index page"
  let empty_deleted = index_write.delete(empty_inserted, 2, keys, [value.SqlInt(5)], limits)?
  assert walk_tree(empty_deleted, 2, keys, true)?.rows == 1, "delete reaches the right child of a zero-cell interior index page"
  let last_deleted = index_write.delete(empty_deleted, 2, keys, [value.SqlInt(2)], limits)?
  let collapsed = walk_tree(last_deleted, 2, keys, true)?
  assert collapsed.rows == 0, "deleting the last entry of a zero-cell interior index root leaves an empty leaf root"
  checks += 1

  var null_right_overlay = base_overlay()?
  let interior_ok = interior_image(2, [small_cell_interior(3, 5, 1)?], 4)?
  var zeroed = interior_ok
  for offset in [8, 9, 10, 11] {
    zeroed = patched_byte(zeroed, offset, 0)
  }
  null_right_overlay["2"] = zeroed
  null_right_overlay["3"] = leaf_image(3, [small_cell_leaf(5, 1)?])?
  null_right_overlay["4"] = leaf_image(4, [small_cell_leaf(9, 2)?])?
  let null_right = make_snapshot(null_right_overlay, 4)
  assert index_write.insert(null_right, 2, keys, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses an interior page with no right child"
  assert index_write.delete(null_right, 2, keys, [value.SqlInt(5)], limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses an interior page with no right child"
  assert walk_tree(null_right, 2, keys, true) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects an interior page with no right child"
  checks += 1

  var table_overlay = base_overlay()?
  table_overlay["2"] = pagecodec.encode(pagecodec.PageContent(kind: pagecodec.LeafTable, cells: [], right_child: null), 2, 512, 512, null)?
  let table_root = make_snapshot(table_overlay, 2)
  assert index_write.insert(table_root, 2, keys, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses a table page root"
  assert index_write.delete(table_root, 2, keys, [value.SqlInt(1)], limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses a table page root"
  assert walk_tree(table_root, 2, keys, true) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects a table page root"
  checks += 1

  let out_of_range_overlay = base_overlay()?
  let out_of_range_root = make_snapshot(out_of_range_overlay, 2)
  assert index_write.insert(out_of_range_root, 99, keys, record2, limits) is Err(failure.DbError.Corrupt {page: 99, ..}), "insert refuses a root outside the snapshot"
  assert index_write.delete(out_of_range_root, 99, keys, [value.SqlInt(1)], limits) is Err(failure.DbError.Corrupt {page: 99, ..}), "delete refuses a root outside the snapshot"
  checks += 1

  var short_overlay = base_overlay()?
  short_overlay["2"] = leaf_image(2, [leaf_cell_of([value.SqlInt(5)])?])?
  let short_root = make_snapshot(short_overlay, 2)
  assert index_write.insert(short_root, 2, keys2, [value.SqlInt(7), value.SqlInt(1)], limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses a record shorter than the key parts"
  assert index_write.delete(short_root, 2, keys2, [value.SqlInt(5), value.SqlInt(1)], limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses a record shorter than the key parts"
  assert walk_tree(short_root, 2, keys2, true) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects a record shorter than the key parts"
  checks += 1

  var bound_overlay = base_overlay()?
  bound_overlay["2"] = interior_image(2, [small_cell_interior(3, 10, 1)?], 4)?
  bound_overlay["3"] = leaf_image(3, [small_cell_leaf(10, 2)?])?
  bound_overlay["4"] = leaf_image(4, [small_cell_leaf(20, 3)?])?
  let bound_root = make_snapshot(bound_overlay, 4)
  assert index_write.insert(bound_root, 2, keys, [value.SqlInt(7), value.SqlInt(1)], limits) is Err(failure.DbError.Corrupt {page: 3, ..}), "insert refuses a key equal to the parent bound"
  assert index_write.delete(bound_root, 2, keys, [value.SqlInt(7)], limits) is Err(failure.DbError.Corrupt {page: 3, ..}), "delete refuses a key equal to the parent bound"
  assert walk_tree(bound_root, 2, keys, true) is Err(failure.DbError.Corrupt {page: 3, ..}), "the structure walk detects a key equal to the parent bound"
  checks += 1

  var child_overlay = base_overlay()?
  child_overlay["2"] = interior_image(2, [small_cell_interior(9, 5, 1)?], 3)?
  child_overlay["3"] = leaf_image(3, [small_cell_leaf(10, 2)?])?
  let bad_child = make_snapshot(child_overlay, 3)
  assert index_write.insert(bad_child, 2, keys, [value.SqlInt(1), value.SqlInt(1)], limits) is Err(failure.DbError.Corrupt {page: 9, ..}), "insert refuses an interior child outside the database"
  assert index_write.delete(bad_child, 2, keys, [value.SqlInt(1)], limits) is Err(failure.DbError.Corrupt {page: 9, ..}), "delete refuses an interior child outside the database"
  assert walk_tree(bad_child, 2, keys, true) is Err(failure.DbError.Corrupt {page: 9, ..}), "the structure walk detects an interior child outside the database"
  checks += 1

  var pointer_overlay = base_overlay()?
  let good_leaf = leaf_image(2, [small_cell_leaf(5, 1)?])?
  pointer_overlay["2"] = patched_byte(patched_byte(good_leaf, 0, 255), 1, 240)
  let bad_pointer = make_snapshot(pointer_overlay, 2)
  assert index_write.insert(bad_pointer, 2, keys, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses a cell pointer outside the page"
  assert index_write.delete(bad_pointer, 2, keys, [value.SqlInt(5)], limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses a cell pointer outside the page"
  assert walk_tree(bad_pointer, 2, keys, true) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects a cell pointer outside the page"
  checks += 1

  let big_size = 600
  let local_len = pagecodec.index_local_length(512, big_size)?
  assert local_len == 92, f"payload size 600 keeps 92 local bytes at 512, got {local_len}"
  var cycle_overlay = base_overlay()?
  var cycle_cells: List[pagecodec.Cell] = [pagecodec.IndexLeaf(pagecodec.IndexLeafCell(payload_size: big_size, local_payload: zeroes(local_len), overflow_page: 3))]
  cycle_overlay["2"] = pagecodec.encode(pagecodec.PageContent(kind: pagecodec.LeafIndex, cells: cycle_cells, right_child: null), 2, 512, 512, null)?
  cycle_overlay["3"] = pagecodec.encode_overflow_page(pagecodec.OverflowPage(next_page: 4, data: zeroes(100)), 3, 512, 512)?
  cycle_overlay["4"] = pagecodec.encode_overflow_page(pagecodec.OverflowPage(next_page: 3, data: zeroes(100)), 4, 512, 512)?
  let cycle = make_snapshot(cycle_overlay, 4)
  assert index_write.delete(cycle, 2, keys, [value.SqlInt(7)], limits) is Err(failure.DbError.Corrupt {page: 3, ..}), "delete refuses an overflow cycle"
  assert index_write.insert(cycle, 2, keys, [value.SqlInt(7), value.SqlInt(1)], limits) is Err(failure.DbError.Corrupt {page: 3, ..}), "insert refuses an overflow cycle"
  assert index_write.clear(cycle, 2, limits) is Err(failure.DbError.Corrupt {page: 3, ..}), "clear refuses an overflow cycle"
  assert walk_tree(cycle, 2, keys, true) is Err(failure.DbError.Corrupt {page: 3, ..}), "the structure walk detects an overflow cycle"
  checks += 1

  var far_overlay = base_overlay()?
  var far_cells: List[pagecodec.Cell] = [pagecodec.IndexLeaf(pagecodec.IndexLeafCell(payload_size: big_size, local_payload: zeroes(local_len), overflow_page: 9))]
  far_overlay["2"] = pagecodec.encode(pagecodec.PageContent(kind: pagecodec.LeafIndex, cells: far_cells, right_child: null), 2, 512, 512, null)?
  let far = make_snapshot(far_overlay, 2)
  assert index_write.delete(far, 2, keys, [value.SqlInt(7)], limits) is Err(failure.DbError.Corrupt {page: 9, ..}), "delete refuses an overflow page outside the database"
  assert index_write.insert(far, 2, keys, [value.SqlInt(7), value.SqlInt(1)], limits) is Err(failure.DbError.Corrupt {page: 9, ..}), "insert refuses an overflow page outside the database"
  assert index_write.clear(far, 2, limits) is Err(failure.DbError.Corrupt {page: 9, ..}), "clear refuses an overflow page outside the database"
  assert walk_tree(far, 2, keys, true) is Err(failure.DbError.Corrupt {page: 9, ..}), "the structure walk detects an overflow page outside the database"
  checks += 1

  Ok(checks)
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?

  let basic = check_basic(dir)?
  let split = check_split_and_clear(dir)?
  let ordering = check_ordering(dir)?
  let secondary = check_secondary(dir)?
  let corrupt = check_corrupt(dir)?
  var random_ops = 0
  var random_checks = 0
  for page_size in [512, 4096, 65536] {
    let steps = if page_size == 65536 { 120 } else { 300 }
    let stats = check_oracle_int(dir, page_size, steps, 20261225 + page_size)?
    random_ops += stats.ops
    random_checks += stats.checks
    print f"random int page_size={page_size} operations={stats.ops} checks={stats.checks}"
  }
  let composite = check_oracle_composite(dir, 300, 20261299)?
  random_ops += composite.ops
  random_checks += composite.checks
  print f"random composite page_size=512 operations={composite.ops} checks={composite.checks}"
  assert random_ops > 0 and random_checks > 0, "the random oracle ran"
  print f"reference basic_checks={basic} split_checks={split} ordering_checks={ordering} secondary_checks={secondary} corrupt_checks={corrupt} random_operations={random_ops} integrity_checks={random_checks} disagreements=0"
  print "reference ok"
}
