##! Reference tests for the rowid table b-tree writer: create_root, insert, replace, delete and clear on snapshots, checked against an in-memory sorted map and a page-accounting tree walk, then materialized into files at page sizes 512, 4096 and 65536 for SQLite's PRAGMA integrity_check and SELECT, plus crafted corrupt trees and negative controls.

use src.contracts.failure
use src.contracts.page as cpage
use src.contracts.transaction
use src.contracts.value
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.space
use src.storage.tree.source
use src.storage.tree.table
use src.storage.tree.table_write
use src.storage.tree.types as tree

type Entry = {rowid: Int, payload: Bytes}
type RunStats = {ops: Int, checks: Int}
type WalkStats = {pages: Int, rows: Int, max_depth: Int}
type Frame = {
  page: Int,
  depth: Int,
  has_lo: Bool,
  lo: Int,
  has_hi: Bool,
  hi: Int,
  reach_hi: Bool,
}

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

proc encode_blob(payload: Bytes) -> Result[Bytes] {
  record.encode([value.SqlBlob(payload)])
}

pure upsert(entries: List[Entry], rowid: Int, payload: Bytes) -> List[Entry] {
  var out: List[Entry] = []
  var done = false
  for entry in entries {
    if entry.rowid == rowid {
      out += [Entry(rowid: rowid, payload: payload)]
      done = true
    } else if !done and entry.rowid > rowid {
      out += [Entry(rowid: rowid, payload: payload)]
      out += [entry]
      done = true
    } else {
      out += [entry]
    }
  }
  if !done {
    out += [Entry(rowid: rowid, payload: payload)]
  }
  out
}

pure remove_entry(entries: List[Entry], rowid: Int) -> List[Entry] {
  var out: List[Entry] = []
  for entry in entries {
    if entry.rowid != rowid {
      out += [entry]
    }
  }
  out
}

pure find_entry(entries: List[Entry], rowid: Int) -> Entry? {
  for entry in entries {
    if entry.rowid == rowid {
      return entry
    }
  }
  null
}

proc require_entries(actual: List[Entry], expected: List[Entry], label: Str) -> Result[Unit] {
  if actual.len() != expected.len() {
    return Err(failure.DbError.Misuse(message: f"{label}: row count {actual.len()} does not match {expected.len()}"))
  }
  for i in range(expected.len()) {
    if actual[i].rowid != expected[i].rowid {
      return Err(failure.DbError.Misuse(message: f"{label}: row {i} rowid {actual[i].rowid} does not match {expected[i].rowid}"))
    }
    if actual[i].payload != expected[i].payload {
      return Err(failure.DbError.Misuse(message: f"{label}: row {i} rowid {expected[i].rowid} payload length {actual[i].payload.len()} does not match {expected[i].payload.len()}"))
    }
  }
  Ok(())
}

proc scan_entries(snapshot: cpage.Snapshot, root: Int, direction: tree.Direction, max_payload: Int) -> Result[List[Entry]] {
  var out: List[Entry] = []
  for row in table.scan(snapshot, root, direction, null, max_payload) {
    let values = record.decode(row.record)?
    match values[0] {
      value.SqlBlob(payload) => out += [Entry(rowid: row.rowid, payload: payload)]
      else => return Err(failure.DbError.Corrupt(page: root, message: "row record is not a single blob"))
    }
  }
  Ok(out)
}

pure leaf_cell(cell: pagecodec.Cell, page_number: Int) -> Result[pagecodec.TableLeafCell] {
  match cell {
    pagecodec.TableLeaf(c) => Ok(c)
    else => Err(failure.DbError.Corrupt(page: page_number, message: "expected a table leaf cell"))
  }
}

pure interior_cell(cell: pagecodec.Cell, page_number: Int) -> Result[pagecodec.TableInteriorCell] {
  match cell {
    pagecodec.TableInterior(c) => Ok(c)
    else => Err(failure.DbError.Corrupt(page: page_number, message: "expected a table interior cell"))
  }
}

## Walks the table b-tree at root: validates strict rowid and key order, parent bounds, interior keys equal to their left subtree maximum, overflow chains, payload lengths, freelist structure, and that every page 1..page_count is accounted exactly once.
proc walk_tree(snapshot: cpage.Snapshot, root: Int) -> Result[WalkStats] {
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
  var stack: List[Frame] = [Frame(page: root, depth: 1, has_lo: false, lo: 0, has_hi: false, hi: 0, reach_hi: false)]
  var rows = 0
  var max_depth = 0
  var tree_pages = 0
  while stack.len() > 0 {
    let frame = stack[stack.len() - 1]
    stack = stack[..stack.len() - 1]
    if frame.depth > tree.max_depth() {
      return Err(failure.DbError.Corrupt(page: frame.page, message: f"table tree depth exceeds {tree.max_depth()}"))
    }
    if frame.page < 1 or frame.page > page_count {
      return Err(failure.DbError.Corrupt(page: frame.page, message: f"page {frame.page} is outside 1..{page_count}"))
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
      pagecodec.LeafTable => {
        if decoded.cells.len() == 0 and (frame.has_lo or frame.has_hi or frame.reach_hi) {
          return Err(failure.DbError.Corrupt(page: frame.page, message: "empty table leaf is not the root"))
        }
        var has_prev = false
        var prev = 0
        for cell in decoded.cells {
          let c = leaf_cell(cell, frame.page)?
          if has_prev and c.rowid <= prev {
            return Err(failure.DbError.Corrupt(page: frame.page, message: "table leaf rowids are not strictly increasing"))
          }
          if frame.has_lo and c.rowid <= frame.lo {
            return Err(failure.DbError.Corrupt(page: frame.page, message: f"rowid {c.rowid} is not above the parent lower bound {frame.lo}"))
          }
          if frame.has_hi and c.rowid > frame.hi {
            return Err(failure.DbError.Corrupt(page: frame.page, message: f"rowid {c.rowid} is above the parent upper bound {frame.hi}"))
          }
          let local_len = pagecodec.table_leaf_local_length(usable, c.payload_size)?
          if c.local_payload.len() != local_len {
            return Err(failure.DbError.Corrupt(page: frame.page, message: "table leaf local payload length does not match payload size"))
          }
          var assembled = c.local_payload.len()
          if c.overflow_page != null {
            if local_len >= c.payload_size {
              return Err(failure.DbError.Corrupt(page: frame.page, message: "table leaf cell has an overflow page for a local payload"))
            }
            let capacity = usable - 4
            var next = c.overflow_page ?? 0
            while assembled < c.payload_size {
              if next == 0 {
                return Err(failure.DbError.Corrupt(page: frame.page, message: f"overflow chain holds {assembled} payload bytes, cell declares {c.payload_size}"))
              }
              if next < 2 or next > page_count {
                return Err(failure.DbError.Corrupt(page: next, message: f"overflow page {next} is outside the database"))
              }
              if pagecodec.is_lock_byte_page(next, page_size) {
                return Err(failure.DbError.Corrupt(page: next, message: "overflow chain enters the lock-byte page"))
              }
              let over_key = f"{next}"
              if seen.get(over_key) is Ok(_) {
                return Err(failure.DbError.Corrupt(page: next, message: f"page {next} is reached more than once"))
              }
              seen[over_key] = true
              tree_pages += 1
              let over_image = source.read_page(snapshot, next)?
              let over = pagecodec.decode_overflow_page(over_image, next, usable)?
              let remaining = c.payload_size - assembled
              if over.data.len() < remaining {
                let take = over.data.len()
                if take != capacity {
                  return Err(failure.DbError.Corrupt(page: next, message: "overflow page holds fewer bytes than its capacity before the last page"))
                }
                assembled += take
                next = over.next_page
              } else {
                assembled = c.payload_size
                if over.next_page != 0 {
                  return Err(failure.DbError.Corrupt(page: next, message: "overflow chain has pages past the declared payload size"))
                }
              }
            }
            if assembled != c.payload_size {
              return Err(failure.DbError.Corrupt(page: frame.page, message: f"overflow chain holds {assembled} payload bytes, cell declares {c.payload_size}"))
            }
          } else {
            if local_len < c.payload_size {
              return Err(failure.DbError.Corrupt(page: frame.page, message: "payload needs an overflow page but the cell has none"))
            }
            if assembled != c.payload_size {
              return Err(failure.DbError.Corrupt(page: frame.page, message: "table leaf payload size does not match the local payload"))
            }
          }
          prev = c.rowid
          has_prev = true
          rows += 1
        }
        if frame.reach_hi and (!has_prev or prev != frame.hi) {
          return Err(failure.DbError.Corrupt(page: frame.page, message: f"subtree maximum {prev} does not equal the interior key {frame.hi}"))
        }
      }
      pagecodec.InteriorTable => {
        let n = decoded.cells.len()
        let right = decoded.right_child ?? 0
        if right <= 0 {
          return Err(failure.DbError.Corrupt(page: frame.page, message: "interior table page has no right child"))
        }
        var lefts: List[pagecodec.TableInteriorCell] = []
        var has_prev_key = false
        var prev_key = 0
        for cell in decoded.cells {
          let ic = interior_cell(cell, frame.page)?
          if has_prev_key and ic.key <= prev_key {
            return Err(failure.DbError.Corrupt(page: frame.page, message: "interior table keys are not strictly increasing"))
          }
          if frame.has_lo and ic.key <= frame.lo {
            return Err(failure.DbError.Corrupt(page: frame.page, message: f"interior key {ic.key} is not above the parent lower bound {frame.lo}"))
          }
          if frame.has_hi and ic.key > frame.hi {
            return Err(failure.DbError.Corrupt(page: frame.page, message: f"interior key {ic.key} is above the parent upper bound {frame.hi}"))
          }
          lefts += [ic]
          prev_key = ic.key
          has_prev_key = true
        }
        let right_has_lo = if n > 0 { true } else { frame.has_lo }
        let right_lo = if n > 0 { prev_key } else { frame.lo }
        stack += [Frame(page: right, depth: frame.depth + 1, has_lo: right_has_lo, lo: right_lo, has_hi: frame.has_hi, hi: frame.hi, reach_hi: frame.reach_hi)]
        var i = lefts.len()
        while i > 0 {
          i -= 1
          let ic = lefts[i]
          let child_has_lo = if i > 0 { true } else { frame.has_lo }
          let child_lo = if i > 0 { lefts[i - 1].key } else { frame.lo }
          stack += [Frame(page: ic.left_child, depth: frame.depth + 1, has_lo: child_has_lo, lo: child_lo, has_hi: true, hi: ic.key, reach_hi: true)]
        }
      }
      else => return Err(failure.DbError.Corrupt(page: frame.page, message: f"page {frame.page} is not a table b-tree page"))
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
  if seen.len() != page_count {
    return Err(failure.DbError.Corrupt(page: 1, message: f"page accounting marked {seen.len()} pages, snapshot has {page_count}"))
  }
  Ok(WalkStats(pages: tree_pages, rows: rows, max_depth: max_depth))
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

pure cell_text(cell: Union[Int, Float, Str, Bytes]?) -> Str? {
  let any: Any = cell
  if any is Str {
    let value: Str = any
    return value
  }
  null
}

## True when integrity_check reports ok or only pages outside every b-tree, which a database without a schema row for its scratch root produces.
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

proc sqlite_rows(path: Path) -> Result[List[Entry]] {
  let db = sqlite.open(path)?
  let answer = db.query("SELECT rowid, b FROM t ORDER BY rowid")
  db.close()
  let result = answer?
  var out: List[Entry] = []
  for row in result.rows {
    let id_value = int_cell(row[0])
    if id_value == null {
      return Err(failure.DbError.Misuse(message: "SQLite rowid column is not an integer"))
    }
    let blob_value = blob_cell(row[1])
    if blob_value == null {
      return Err(failure.DbError.Misuse(message: "SQLite b column is not a blob"))
    }
    out += [Entry(rowid: id_value ?? 0, payload: blob_value ?? bytes.from_text(""))]
  }
  Ok(out)
}

proc verify_state(snapshot: cpage.Snapshot, root: Int, entries: List[Entry], out_path: Path, label: Str, with_schema: Bool) -> Result[WalkStats] {
  let stats = walk_tree(snapshot, root)?
  if stats.rows != entries.len() {
    return Err(failure.DbError.Misuse(message: f"{label}: tree holds {stats.rows} rows, expected {entries.len()}"))
  }
  let forward = scan_entries(snapshot, root, tree.Forward, 1000000)?
  require_entries(forward, entries, f"{label} forward scan")?
  let backward = scan_entries(snapshot, root, tree.Backward, 1000000)?
  var reversed: List[Entry] = []
  var i = entries.len()
  while i > 0 {
    i -= 1
    reversed += [entries[i]]
  }
  require_entries(backward, reversed, f"{label} backward scan")?
  materialize(snapshot, out_path)?
  let lines = integrity_lines(out_path)?
  if with_schema {
    if lines.len() != 1 or lines[0] != "ok" {
      return Err(failure.DbError.Misuse(message: f"{label}: integrity_check reported {joined(lines)}"))
    }
    let oracle = sqlite_rows(out_path)?
    require_entries(oracle, entries, f"{label} SQLite rows")?
  } else {
    if !clean_without_schema(lines) {
      return Err(failure.DbError.Misuse(message: f"{label}: integrity_check reported {joined(lines)}"))
    }
  }
  Ok(stats)
}

proc check_basic(dir: Path) -> Result[Int] {
  var checks = 0
  let path = dir / "basic.db"
  let limits = lim(1000)
  let base_db = space.new_database(512)?
  let fresh = space.open(base_db)?
  let created = table_write.create_root(fresh, limits)?
  assert created.page == 2, f"create_root allocates page 2, got {created.page}"
  var snapshot = created.snapshot
  let header0 = space.read_header(snapshot)?
  assert header0.page_count == 2 and header0.freelist_pages == 0, "create_root grows the database to two pages with no freelist"
  var entries: List[Entry] = []
  let _ = verify_state(snapshot, 2, entries, path, "empty root", false)?
  checks += 1
  let min_rowid = -9223372036854775807 - 1
  let max_rowid = 9223372036854775807
  var seed = 1234
  for rowid in [5, -1, max_rowid, min_rowid, 0, 100, 17] {
    seed = advance(seed)
    let payload = make_payload(1 + seed % 9, seed)?
    snapshot = table_write.insert(snapshot, 2, rowid, encode_blob(payload)?, limits)?
    entries = upsert(entries, rowid, payload)
  }
  let _ = verify_state(snapshot, 2, entries, path, "basic inserts", false)?
  checks += 1
  for rowid in [min_rowid, -1, 0, 5, 17, 100, max_rowid] {
    let found = table.seek(snapshot, 2, rowid, 1000000)?
    assert found != null, f"seek finds {rowid}"
    let row = found ?? table.TableRow(rowid: 0, record: bytes.from_text(""))
    assert row.rowid == rowid, f"seek returns rowid {rowid}"
    let expected = find_entry(entries, rowid)
    assert expected != null, f"the map holds rowid {rowid}"
    let item = expected ?? Entry(rowid: 0, payload: bytes.from_text(""))
    let decoded = record.decode(row.record)?
    match decoded[0] {
      value.SqlBlob(payload) => assert payload == item.payload, f"seek returns the payload for {rowid}",
      else => assert false, "seek record is not a single blob",
    }
  }
  for missing in [-1000, 1, 6, 99, 1000] {
    assert (table.seek(snapshot, 2, missing, 1000000)?) == null, f"seek misses {missing}"
  }
  seed = advance(seed)
  let replaced = make_payload(60, seed)?
  snapshot = table_write.insert(snapshot, 2, 5, encode_blob(replaced)?, limits)?
  entries = upsert(entries, 5, replaced)
  let _ = verify_state(snapshot, 2, entries, path, "basic replace", false)?
  checks += 1
  seed = advance(seed)
  let big = make_payload(900, seed)?
  snapshot = table_write.insert(snapshot, 2, -1, encode_blob(big)?, limits)?
  entries = upsert(entries, -1, big)
  let after_big = space.read_header(snapshot)?
  assert after_big.page_count > 2, "an overflowing record allocates overflow pages"
  let _ = verify_state(snapshot, 2, entries, path, "basic overflow", false)?
  checks += 1
  seed = advance(seed)
  let small = make_payload(5, seed)?
  snapshot = table_write.insert(snapshot, 2, -1, encode_blob(small)?, limits)?
  entries = upsert(entries, -1, small)
  let after_small = space.read_header(snapshot)?
  assert after_small.freelist_pages > 0, "replacing an overflowing row frees its overflow chain onto the freelist"
  let _ = verify_state(snapshot, 2, entries, path, "basic overflow freed", false)?
  checks += 1
  let before_absent = space.read_header(snapshot)?
  let unchanged = table_write.delete(snapshot, 2, 424242, limits)?
  let after_absent = space.read_header(unchanged)?
  assert after_absent.change_counter == before_absent.change_counter and after_absent.page_count == before_absent.page_count and after_absent.freelist_pages == before_absent.freelist_pages, "deleting an absent rowid does not write"
  snapshot = unchanged
  let _ = verify_state(snapshot, 2, entries, path, "basic absent delete", false)?
  checks += 1
  for rowid in entries_rowids(entries) {
    snapshot = table_write.delete(snapshot, 2, rowid, limits)?
    entries = remove_entry(entries, rowid)
  }
  assert entries.len() == 0, "every row was deleted"
  let final_header = space.read_header(snapshot)?
  assert final_header.freelist_pages == snapshot.page_count - 2, f"deleting every row leaves only the root: {final_header.freelist_pages} free of {snapshot.page_count} pages"
  let _ = verify_state(snapshot, 2, entries, path, "basic emptied", false)?
  checks += 1
  snapshot = table_write.clear(snapshot, 2, limits)?
  let _ = verify_state(snapshot, 2, entries, path, "basic clear empty", false)?
  checks += 1
  Ok(checks)
}

pure entries_rowids(entries: List[Entry]) -> List[Int] {
  var ids: List[Int] = []
  for entry in entries {
    ids += [entry.rowid]
  }
  ids
}

proc check_split_and_clear(dir: Path) -> Result[Int] {
  var checks = 0
  let limits = lim(100000)
  let path = dir / "split.db"
  let base_db = space.new_database(512)?
  let fresh = space.open(base_db)?
  let created = table_write.create_root(fresh, limits)?
  var snapshot = created.snapshot
  var entries: List[Entry] = []
  var max_depth = 0
  let count = 1400
  for i in range(count) {
    let rowid = i * 2 - 700
    let payload = make_payload(30, i * 13 + 7)?
    snapshot = table_write.insert(snapshot, 2, rowid, encode_blob(payload)?, limits)?
    entries = upsert(entries, rowid, payload)
  }
  let stats = verify_state(snapshot, 2, entries, path, "split ascending", false)?
  max_depth = stats.max_depth
  assert snapshot.page_count > 50, f"1400 rows spread over many pages, got {snapshot.page_count}"
  assert max_depth >= 3, f"1400 small rows at 512 bytes reach depth 3, got {max_depth}"
  checks += 1
  for rowid in entries_rowids(entries) {
    if rowid % 4 == 0 {
      snapshot = table_write.delete(snapshot, 2, rowid, limits)?
      entries = remove_entry(entries, rowid)
    }
  }
  let _ = verify_state(snapshot, 2, entries, path, "split deletes", false)?
  checks += 1
  snapshot = table_write.clear(snapshot, 2, limits)?
  entries = []
  let cleared = space.read_header(snapshot)?
  assert cleared.freelist_pages == snapshot.page_count - 2, f"clear frees every page but the root: {cleared.freelist_pages} free of {snapshot.page_count} pages"
  let _ = verify_state(snapshot, 2, entries, path, "split cleared", false)?
  checks += 1
  let pages_before = snapshot.page_count
  for i in range(60) {
    let rowid = 10000 + i * 3
    let payload = make_payload(20, i * 29 + 3)?
    snapshot = table_write.insert(snapshot, 2, rowid, encode_blob(payload)?, limits)?
    entries = upsert(entries, rowid, payload)
  }
  assert snapshot.page_count == pages_before, f"reinserting after clear reuses the freelist without growing: {snapshot.page_count} vs {pages_before}"
  let _ = verify_state(snapshot, 2, entries, path, "split reinserted", false)?
  checks += 1
  let fresh_path = dir / "descending.db"
  let base_db2 = space.new_database(4096)?
  let fresh2 = space.open(base_db2)?
  let created2 = table_write.create_root(fresh2, limits)?
  var descending = created2.snapshot
  var desc_entries: List[Entry] = []
  for i in range(500) {
    let rowid = 1000 - i * 3
    let payload = make_payload(100, i * 17 + 5)?
    descending = table_write.insert(descending, 2, rowid, encode_blob(payload)?, limits)?
    desc_entries = upsert(desc_entries, rowid, payload)
  }
  let _ = verify_state(descending, 2, desc_entries, fresh_path, "descending 4096", false)?
  checks += 1
  descending = table_write.clear(descending, 2, limits)?
  desc_entries = []
  let _ = verify_state(descending, 2, desc_entries, fresh_path, "descending cleared", false)?
  checks += 1
  Ok(checks + max_depth * 0)
}

proc check_oracle(dir: Path, page_size: Int, steps: Int, seed_start: Int) -> Result[RunStats] {
  let base_path = dir / f"base_{page_size}.db"
  let out_path = dir / f"random_{page_size}.db"
  {
    let db = sqlite.open(base_path)?
    let _ = db.execute(f"PRAGMA page_size={page_size}")?
    let _ = db.execute("CREATE TABLE t(b BLOB)")?
    db.close()
  }
  let limits = lim(1000000)
  var snapshot = space.open(source.open_quiescent(base_path)?)?
  let usable = snapshot.format.usable_size
  var entries: List[Entry] = []
  var seed = seed_start
  var ops = 0
  var checks = 0
  let specials = [-9223372036854775806, -100000, -7, -1, 0, 1, 2, 700, 100000, 9223372036854775806]
  for rid in specials {
    seed = advance(seed)
    let payload = make_payload(1 + seed % 40, seed)?
    snapshot = table_write.insert(snapshot, 2, rid, encode_blob(payload)?, limits)?
    entries = upsert(entries, rid, payload)
    ops += 1
  }
  for step in range(steps) {
    seed = advance(seed)
    let action = seed % 10
    seed = advance(seed)
    var rowid = 0
    if seed % 4 == 0 {
      rowid = specials[(seed / 4) % specials.len()]
    } else {
      rowid = -200 + (seed % 600)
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
      let payload = make_payload(length, seed)?
      snapshot = table_write.insert(snapshot, 2, rowid, encode_blob(payload)?, limits)?
      entries = upsert(entries, rowid, payload)
    } else if action < 9 {
      snapshot = table_write.delete(snapshot, 2, rowid, limits)?
      entries = remove_entry(entries, rowid)
    } else {
      seed = advance(seed)
      let other = 4000 + seed % 100
      snapshot = table_write.delete(snapshot, 2, other, limits)?
      entries = remove_entry(entries, other)
    }
    ops += 1
    if (step + 1) % 100 == 0 or step == steps - 1 {
      let _ = verify_state(snapshot, 2, entries, out_path, f"random {page_size} step {step + 1}", true)?
      checks += 1
    }
  }
  snapshot = table_write.clear(snapshot, 2, limits)?
  entries = []
  let cleared_header = space.read_header(snapshot)?
  assert cleared_header.freelist_pages == snapshot.page_count - 2, "clear frees every page but the root in the SQLite database"
  let _ = verify_state(snapshot, 2, entries, out_path, f"random {page_size} cleared", true)?
  checks += 1
  let pages_before = snapshot.page_count
  for i in range(20) {
    seed = advance(seed)
    let payload = make_payload(1 + seed % 100, seed)?
    snapshot = table_write.insert(snapshot, 2, i * 3 - 20, encode_blob(payload)?, limits)?
    entries = upsert(entries, i * 3 - 20, payload)
  }
  assert snapshot.page_count == pages_before, "reinserting after clear reuses the SQLite database freelist without growing"
  let _ = verify_state(snapshot, 2, entries, out_path, f"random {page_size} reinserted", true)?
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

pure leaf_image(page_number: Int, cells: List[pagecodec.TableLeafCell]) -> Result[Bytes] {
  var out: List[pagecodec.Cell] = []
  for cell in cells {
    out += [pagecodec.TableLeaf(cell)]
  }
  pagecodec.encode(pagecodec.PageContent(kind: pagecodec.LeafTable, cells: out, right_child: null), page_number, 512, 512, null)
}

pure interior_image(page_number: Int, cells: List[pagecodec.TableInteriorCell], right: Int) -> Result[Bytes] {
  var out: List[pagecodec.Cell] = []
  for cell in cells {
    out += [pagecodec.TableInterior(cell)]
  }
  pagecodec.encode(pagecodec.PageContent(kind: pagecodec.InteriorTable, cells: out, right_child: right), page_number, 512, 512, null)
}

pure local_cell(rowid: Int, length: Int, seed: Int) -> pagecodec.TableLeafCell {
  var values: List[Int] = []
  for i in range(length) {
    values += [(seed + i * 5) % 256]
  }
  pagecodec.TableLeafCell(rowid: rowid, payload_size: length, local_payload: octets(values), overflow_page: null)
}

proc check_corrupt(dir: Path) -> Result[Int] {
  var checks = 0
  let limits = lim(100000)
  let record2 = encode_blob(bytes.from_ints([1, 2])?)?
  let record3 = encode_blob(bytes.from_ints([3])?)?
  let record9 = encode_blob(bytes.from_ints([9, 9])?)?

  var dup_overlay = base_overlay()?
  dup_overlay["2"] = leaf_image(2, [local_cell(5, 2, 1), local_cell(5, 2, 2)])?
  let dup = make_snapshot(dup_overlay, 2)
  assert table_write.insert(dup, 2, 7, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses duplicate leaf rowids"
  assert table_write.delete(dup, 2, 5, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses duplicate leaf rowids"
  assert walk_tree(dup, 2) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects duplicate leaf rowids"
  checks += 1

  var unsorted_overlay = base_overlay()?
  unsorted_overlay["2"] = leaf_image(2, [local_cell(9, 2, 3), local_cell(3, 2, 4)])?
  let unsorted = make_snapshot(unsorted_overlay, 2)
  assert table_write.insert(unsorted, 2, 7, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses unsorted leaf rowids"
  assert table_write.delete(unsorted, 2, 9, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses unsorted leaf rowids"
  assert walk_tree(unsorted, 2) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects unsorted leaf rowids"
  checks += 1

  var keys_overlay = base_overlay()?
  keys_overlay["2"] = interior_image(2, [pagecodec.TableInteriorCell(left_child: 3, key: 20), pagecodec.TableInteriorCell(left_child: 4, key: 10)], 5)?
  keys_overlay["3"] = leaf_image(3, [local_cell(20, 2, 1)])?
  keys_overlay["4"] = leaf_image(4, [local_cell(10, 2, 2)])?
  keys_overlay["5"] = leaf_image(5, [local_cell(30, 2, 3)])?
  let bad_keys = make_snapshot(keys_overlay, 5)
  assert table_write.insert(bad_keys, 2, 7, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses unsorted interior keys"
  assert table_write.delete(bad_keys, 2, 20, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses unsorted interior keys"
  assert walk_tree(bad_keys, 2) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects unsorted interior keys"
  checks += 1

  var empty_interior_overlay = base_overlay()?
  empty_interior_overlay["2"] = interior_image(2, [], 3)?
  empty_interior_overlay["3"] = leaf_image(3, [local_cell(5, 2, 1)])?
  let empty_interior = make_snapshot(empty_interior_overlay, 3)
  let empty_walk = walk_tree(empty_interior, 2)?
  assert empty_walk.rows == 1, "a zero-cell interior page with a right child is a valid b-tree"
  let empty_inserted = table_write.insert(empty_interior, 2, 7, record2, limits)?
  assert walk_tree(empty_inserted, 2)?.rows == 2, "insert reaches the right child of a zero-cell interior page"
  let empty_deleted = table_write.delete(empty_inserted, 2, 5, limits)?
  assert walk_tree(empty_deleted, 2)?.rows == 1, "delete reaches the right child of a zero-cell interior page"
  checks += 1

  var null_right_overlay = base_overlay()?
  let interior_ok = interior_image(2, [pagecodec.TableInteriorCell(left_child: 3, key: 5)], 4)?
  var zeroed = interior_ok
  for offset in [8, 9, 10, 11] {
    zeroed = patched_byte(zeroed, offset, 0)
  }
  null_right_overlay["2"] = zeroed
  null_right_overlay["3"] = leaf_image(3, [local_cell(5, 2, 1)])?
  null_right_overlay["4"] = leaf_image(4, [local_cell(9, 2, 2)])?
  let null_right = make_snapshot(null_right_overlay, 4)
  assert table_write.insert(null_right, 2, 7, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses an interior page with no right child"
  assert table_write.delete(null_right, 2, 5, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses an interior page with no right child"
  assert walk_tree(null_right, 2) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects an interior page with no right child"
  checks += 1

  var index_overlay = base_overlay()?
  index_overlay["2"] = pagecodec.encode(pagecodec.PageContent(kind: pagecodec.LeafIndex, cells: [], right_child: null), 2, 512, 512, null)?
  let index_root = make_snapshot(index_overlay, 2)
  assert table_write.insert(index_root, 2, 7, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses an index page root"
  assert table_write.delete(index_root, 2, 7, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses an index page root"
  assert walk_tree(index_root, 2) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects an index page root"
  checks += 1

  let out_of_range_overlay = base_overlay()?
  let out_of_range_root = make_snapshot(out_of_range_overlay, 2)
  assert table_write.insert(out_of_range_root, 99, 7, record2, limits) is Err(failure.DbError.Corrupt {page: 99, ..}), "insert refuses a root outside the snapshot"
  assert table_write.delete(out_of_range_root, 99, 7, limits) is Err(failure.DbError.Corrupt {page: 99, ..}), "delete refuses a root outside the snapshot"
  checks += 1

  # Overflow chain 3 -> 4 -> 3: the cell declares a payload that needs overflow.
  let big_payload = zeroes(96)
  let big_size = 600
  let local_len = pagecodec.table_leaf_local_length(512, big_size)?
  assert local_len == 92, f"payload size 600 keeps 92 local bytes at 512, got {local_len}"
  var cycle_overlay = base_overlay()?
  cycle_overlay["2"] = leaf_image(2, [pagecodec.TableLeafCell(rowid: 7, payload_size: big_size, local_payload: zeroes(local_len), overflow_page: 3)])?
  cycle_overlay["3"] = pagecodec.encode_overflow_page(pagecodec.OverflowPage(next_page: 4, data: zeroes(100)), 3, 512, 512)?
  cycle_overlay["4"] = pagecodec.encode_overflow_page(pagecodec.OverflowPage(next_page: 3, data: zeroes(100)), 4, 512, 512)?
  let cycle = make_snapshot(cycle_overlay, 4)
  assert table_write.delete(cycle, 2, 7, limits) is Err(failure.DbError.Corrupt {page: 3, ..}), "delete refuses an overflow cycle"
  assert table_write.insert(cycle, 2, 7, record2, limits) is Err(failure.DbError.Corrupt {page: 3, ..}), "replace refuses an overflow cycle"
  assert table_write.clear(cycle, 2, limits) is Err(failure.DbError.Corrupt {page: 3, ..}), "clear refuses an overflow cycle"
  assert walk_tree(cycle, 2) is Err(failure.DbError.Corrupt {page: 3, ..}), "the structure walk detects an overflow cycle"
  checks += 1

  var far_overlay = base_overlay()?
  far_overlay["2"] = leaf_image(2, [pagecodec.TableLeafCell(rowid: 7, payload_size: big_size, local_payload: zeroes(local_len), overflow_page: 9)])?
  let far = make_snapshot(far_overlay, 2)
  assert table_write.delete(far, 2, 7, limits) is Err(failure.DbError.Corrupt {page: 9, ..}), "delete refuses an overflow page outside the database"
  assert table_write.clear(far, 2, limits) is Err(failure.DbError.Corrupt {page: 9, ..}), "clear refuses an overflow page outside the database"
  assert walk_tree(far, 2) is Err(failure.DbError.Corrupt {page: 9, ..}), "the structure walk detects an overflow page outside the database"
  checks += 1

  var child_overlay = base_overlay()?
  child_overlay["2"] = interior_image(2, [pagecodec.TableInteriorCell(left_child: 9, key: 5)], 3)?
  child_overlay["3"] = leaf_image(3, [local_cell(10, 2, 1)])?
  let bad_child = make_snapshot(child_overlay, 3)
  assert table_write.insert(bad_child, 2, 1, record2, limits) is Err(failure.DbError.Corrupt {page: 9, ..}), "insert refuses an interior child outside the database"
  assert table_write.delete(bad_child, 2, 1, limits) is Err(failure.DbError.Corrupt {page: 9, ..}), "delete refuses an interior child outside the database"
  assert walk_tree(bad_child, 2) is Err(failure.DbError.Corrupt {page: 9, ..}), "the structure walk detects an interior child outside the database"
  checks += 1

  var bad_pointer_overlay = base_overlay()?
  let good_leaf = leaf_image(2, [local_cell(5, 2, 1)])?
  bad_pointer_overlay["2"] = patched_byte(patched_byte(good_leaf, 0, 255), 1, 240)
  let bad_pointer = make_snapshot(bad_pointer_overlay, 2)
  assert table_write.insert(bad_pointer, 2, 7, record2, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "insert refuses a cell pointer outside the page"
  assert table_write.delete(bad_pointer, 2, 5, limits) is Err(failure.DbError.Corrupt {page: 2, ..}), "delete refuses a cell pointer outside the page"
  assert walk_tree(bad_pointer, 2) is Err(failure.DbError.Corrupt {page: 2, ..}), "the structure walk detects a cell pointer outside the page"
  checks += 1
  Ok(checks)
}

proc check_vacuum_root(dir: Path) -> Result[Int] {
  let base_path = dir / "vacuum_root.db"
  {
    let db = sqlite.open(base_path)?
    let _ = db.execute("PRAGMA page_size=512")?
    let _ = db.execute("VACUUM")?
    for sql in [
      "CREATE TABLE t(id INTEGER PRIMARY KEY, a INT, b TEXT, c TEXT, r REAL)",
      "CREATE TABLE u(a INT, b INT)",
      "CREATE TABLE dup(a INT)",
      "CREATE TABLE w(k TEXT PRIMARY KEY, v INT, u TEXT UNIQUE) WITHOUT ROWID",
      "CREATE TABLE intpk(a INTEGER PRIMARY KEY, b TEXT)",
      "CREATE TABLE real_t(r REAL)",
    ] {
      let _ = db.execute(sql)?
    }
    db.close()
  }
  let limits = lim(1000000)
  var snapshot = space.open(source.open_quiescent(base_path)?)?
  let first = pagecodec.decode(source.read_page(snapshot, 1)?, 1, snapshot.format.usable_size)?
  assert first.kind is pagecodec.InteriorTable and first.cells.len() == 0, "SQLite leaves a zero-cell interior sqlite_schema root at page 1"
  let rec = record.encode([
    value.SqlText(bytes.from_text("view") ?? bytes.from_text("")),
    value.SqlText(bytes.from_text("v") ?? bytes.from_text("")),
    value.SqlText(bytes.from_text("v") ?? bytes.from_text("")),
    value.SqlInt(0),
    value.SqlText(bytes.from_text("CREATE VIEW v AS SELECT 1") ?? bytes.from_text("")),
  ])?
  snapshot = table_write.insert(snapshot, 1, 8, rec, limits)?
  let out_path = dir / "vacuum_root_out.db"
  materialize(snapshot, out_path)?
  let lines = integrity_lines(out_path)?
  assert lines.len() == 1 and lines[0] == "ok", f"SQLite integrity_check after inserting into a zero-cell interior root: {joined(lines)}"
  {
    let db = sqlite.open(out_path)?
    let view = db.query("SELECT name FROM sqlite_schema WHERE type='view'")?
    let count = db.query("SELECT count(*) FROM sqlite_schema")?
    db.close()
    assert view.rows.len() == 1, "the view row is visible through SQLite"
    let any_count: Any = count.rows[0][0]
    if any_count is Int { let n: Int = any_count
      assert n == 8, f"sqlite_schema has 8 rows after the insert, got {n}" }
  }
  snapshot = table_write.delete(snapshot, 1, 8, limits)?
  materialize(snapshot, out_path)?
  let after = integrity_lines(out_path)?
  assert after.len() == 1 and after[0] == "ok", f"SQLite integrity_check after deleting from a zero-cell interior root: {joined(after)}"
  Ok(1)
}

proc main() {
  let base = p".work/tmp"
  base.mkdir()?
  let root = fs.tempdir_in(base)?
  defer { root.close()? }
  let dir = root.host_path()?
  let vacuum_root = check_vacuum_root(dir)?

  let basic = check_basic(dir)?
  let split = check_split_and_clear(dir)?
  let corrupt = check_corrupt(dir)?
  var random_ops = 0
  var random_checks = 0
  for page_size in [512, 4096, 65536] {
    let steps = if page_size == 65536 { 120 } else { 300 }
    let stats = check_oracle(dir, page_size, steps, 20261225 + page_size)?
    random_ops += stats.ops
    random_checks += stats.checks
    print f"random page_size={page_size} operations={stats.ops} checks={stats.checks}"
  }
  assert random_ops > 0 and random_checks >= 10, "the random oracle ran"
  print f"reference basic_checks={basic} split_checks={split} corrupt_checks={corrupt} vacuum_root_checks={vacuum_root} random_operations={random_ops} integrity_checks={random_checks} disagreements=0"
  print "reference ok"
}
