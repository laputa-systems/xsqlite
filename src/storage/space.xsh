##! Writable page space on an immutable snapshot: new databases, page writes, allocation and freeing, the SQLite freelist and header bookkeeping around them, auto-vacuum pointer maps and the FULL auto-vacuum commit step and incremental vacuum. No file is written and no lock is taken; changed pages live in the snapshot overlay.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.contracts.value
use src.storage.codec.header
use src.storage.codec.page as pagecodec
use src.storage.codec.record
use src.storage.tree.source

type Loaded = {header: header.DbHeader, page1: Bytes}
type PtrEntry = {kind: Int, parent: Int}
type FreeInfo = {pages: Map[Bool], count: Int}
type TreeScan = {entries: Map[PtrEntry], roots: List[Int], schema_rows: Int}
type Analysis = {entries: Map[PtrEntry], roots: List[Int], max_root: Int, free_count: Int, schema_rows: Int, ptrmap_pages: List[Int], ptrmap_images: Map[Bytes]}
type FreeRemove = {overlay: Map[Bytes], trunk: Int, pages: Int}

## The snapshot and step count returned by incremental vacuum.
export type VacuumResult = {snapshot: page.Snapshot, steps: Int}

pure default_limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 0, sql_bytes: 0, expression_depth: 0, compound_terms: 0, columns: 0, parameters: 0, trigger_depth: 0, dirty_pages: 1000, sort_rows: 0)
}

pure is_auto_header(db_header: header.DbHeader) -> Bool {
  db_header.largest_root_page != 0 or db_header.incremental_vacuum != 0
}

pure zero_list(length: Int) -> List[Int] {
  var out: List[Int] = []
  for _ in range(length) {
    out += [0]
  }
  out
}

pure with_overlay(snapshot: page.Snapshot, overlay: Map[Bytes], page_count: Int) -> page.Snapshot {
  page.Snapshot(path: snapshot.path, base: snapshot.base, format: snapshot.format, page_count: page_count, overlay: overlay, frames: snapshot.frames, wal_path: snapshot.wal_path)
}

proc collect_freelist(snapshot: page.Snapshot, db_header: header.DbHeader, usable: Int, page_size: Int) -> Result[FreeInfo, failure.DbError] {
  var pages: Map[Bool] = {}
  var count = 0
  var trunk = db_header.freelist_trunk
  var steps = 0
  while trunk != 0 {
    steps += 1
    if steps > snapshot.page_count + 1 {
      return Err(failure.DbError.Corrupt(page: trunk, message: "freelist trunk chain cycles"))
    }
    if trunk < 2 or trunk > snapshot.page_count or pagecodec.is_lock_byte_page(trunk, page_size) or pagecodec.is_pointer_map_page(usable, page_size, trunk) {
      return Err(failure.DbError.Corrupt(page: trunk, message: f"freelist trunk {trunk} is not an allocatable page"))
    }
    let key = f"{trunk}"
    if pages.get(key) is Ok(_) {
      return Err(failure.DbError.Corrupt(page: trunk, message: "freelist trunk chain repeats a page"))
    }
    let image = source.read_page(snapshot, trunk)?
    let decoded = pagecodec.decode_freelist_trunk(image, trunk, usable)?
    pages[key] = true
    count += 1
    for leaf in decoded.leaves {
      if leaf < 2 or leaf > snapshot.page_count or pagecodec.is_lock_byte_page(leaf, page_size) or pagecodec.is_pointer_map_page(usable, page_size, leaf) {
        return Err(failure.DbError.Corrupt(page: trunk, message: f"freelist leaf {leaf} is not an allocatable page"))
      }
      let leaf_key = f"{leaf}"
      if pages.get(leaf_key) is Ok(_) {
        return Err(failure.DbError.Corrupt(page: trunk, message: f"freelist leaf {leaf} appears twice"))
      }
      pages[leaf_key] = true
      count += 1
    }
    trunk = decoded.next_trunk
  }
  if count != db_header.freelist_pages {
    return Err(failure.DbError.Corrupt(page: 1, message: f"freelist walk found {count} pages but the header records {db_header.freelist_pages}"))
  }
  Ok(FreeInfo(pages: pages, count: count))
}

proc collect_root(snapshot: page.Snapshot, root: Int, free_pages: Map[Bool], usable: Int, read_schema: Bool) -> Result[TreeScan, failure.DbError] {
  let page_size = snapshot.format.page_size
  var entries: Map[PtrEntry] = {}
  var roots: List[Int] = []
  var schema_rows = 0
  if root != 1 {
    if root < 2 or root > snapshot.page_count or pagecodec.is_lock_byte_page(root, page_size) or pagecodec.is_pointer_map_page(usable, page_size, root) {
      return Err(failure.DbError.Corrupt(page: root, message: "root page is not an allocatable b-tree page"))
    }
    entries[f"{root}"] = PtrEntry(kind: pagecodec.PTRMAP_ROOTPAGE, parent: 0)
  }
  var pending: List[Int] = [root]
  var steps = 0
  while pending.len() > 0 {
    steps += 1
    if steps > snapshot.page_count + 1 {
      return Err(failure.DbError.Corrupt(page: root, message: "b-tree walk exceeds the page count"))
    }
    let page_index = pending.len() - 1
    let page = pending[page_index]
    pending = pending[..page_index]
    let image = source.read_page(snapshot, page)?
    let decoded = pagecodec.decode(image, page, usable)?
    match decoded.kind {
      pagecodec.InteriorTable => {
        for cell in decoded.cells {
          match cell {
            pagecodec.TableInterior(c) => {
              let child = c.left_child
              if child < 1 or child > snapshot.page_count or pagecodec.is_lock_byte_page(child, page_size) or pagecodec.is_pointer_map_page(usable, page_size, child) {
                return Err(failure.DbError.Corrupt(page: page, message: f"interior child {child} is not a valid page"))
              }
              let child_key = f"{child}"
              if free_pages.get(child_key) is Err(_) and entries.get(child_key) is Err(_) {
                entries[child_key] = PtrEntry(kind: pagecodec.PTRMAP_BTREE, parent: page)
                pending += [child]
              }
            },
            else => { return Err(failure.DbError.Corrupt(page: page, message: "table interior page has a non-interior cell")) },
          }
        }
        let right = decoded.right_child ?? 0
        if right < 1 or right > snapshot.page_count or pagecodec.is_lock_byte_page(right, page_size) or pagecodec.is_pointer_map_page(usable, page_size, right) {
          return Err(failure.DbError.Corrupt(page: page, message: f"interior right child {right} is not a valid page"))
        }
        let right_key = f"{right}"
        if free_pages.get(right_key) is Err(_) and entries.get(right_key) is Err(_) {
          entries[right_key] = PtrEntry(kind: pagecodec.PTRMAP_BTREE, parent: page)
          pending += [right]
        }
      },
      pagecodec.InteriorIndex => {
        for cell in decoded.cells {
          match cell {
            pagecodec.IndexInterior(c) => {
              let child = c.left_child
              if child < 1 or child > snapshot.page_count or pagecodec.is_lock_byte_page(child, page_size) or pagecodec.is_pointer_map_page(usable, page_size, child) {
                return Err(failure.DbError.Corrupt(page: page, message: f"interior child {child} is not a valid page"))
              }
              let child_key = f"{child}"
              if free_pages.get(child_key) is Err(_) and entries.get(child_key) is Err(_) {
                entries[child_key] = PtrEntry(kind: pagecodec.PTRMAP_BTREE, parent: page)
                pending += [child]
              }
              if c.overflow_page != null {
                var current_ov = c.overflow_page ?? 0
                var first_ov = true
                var previous_ov = page
                var ov_steps = 0
                while current_ov != 0 {
                  ov_steps += 1
                  if ov_steps > snapshot.page_count + 1 or current_ov < 2 or current_ov > snapshot.page_count or pagecodec.is_lock_byte_page(current_ov, page_size) or pagecodec.is_pointer_map_page(usable, page_size, current_ov) {
                    return Err(failure.DbError.Corrupt(page: page, message: f"overflow page {current_ov} is not a valid page"))
                  }
                  let ov_key = f"{current_ov}"
                  if free_pages.get(ov_key) is Ok(_) or entries.get(ov_key) is Ok(_) { break }
                  let ov_kind = if first_ov { pagecodec.PTRMAP_OVERFLOW1 } else { pagecodec.PTRMAP_OVERFLOW2 }
                  let ov_parent = if first_ov { page } else { previous_ov }
                  entries[ov_key] = PtrEntry(kind: ov_kind, parent: ov_parent)
                  let ov_image = source.read_page(snapshot, current_ov)?
                  let ov_decoded = pagecodec.decode_overflow_page(ov_image, current_ov, usable)?
                  previous_ov = current_ov
                  first_ov = false
                  current_ov = ov_decoded.next_page
                }
              }
            },
            else => { return Err(failure.DbError.Corrupt(page: page, message: "index interior page has a non-interior cell")) },
          }
        }
        let right = decoded.right_child ?? 0
        if right < 1 or right > snapshot.page_count or pagecodec.is_lock_byte_page(right, page_size) or pagecodec.is_pointer_map_page(usable, page_size, right) {
          return Err(failure.DbError.Corrupt(page: page, message: f"interior right child {right} is not a valid page"))
        }
        let right_key = f"{right}"
        if free_pages.get(right_key) is Err(_) and entries.get(right_key) is Err(_) {
          entries[right_key] = PtrEntry(kind: pagecodec.PTRMAP_BTREE, parent: page)
          pending += [right]
        }
      },
      pagecodec.LeafTable => {
        for cell in decoded.cells {
          match cell {
            pagecodec.TableLeaf(c) => {
              if read_schema {
                var payload = c.local_payload
                var complete = true
                if c.payload_size > payload.len() {
                  var current_ov = c.overflow_page ?? 0
                  var first_ov = true
                  var previous_ov = page
                  var ov_steps = 0
                  while payload.len() < c.payload_size {
                    ov_steps += 1
                    if ov_steps > snapshot.page_count + 1 or current_ov < 2 or current_ov > snapshot.page_count or pagecodec.is_lock_byte_page(current_ov, page_size) or pagecodec.is_pointer_map_page(usable, page_size, current_ov) {
                      return Err(failure.DbError.Corrupt(page: page, message: f"schema overflow page {current_ov} is not a valid page"))
                    }
                    let ov_key = f"{current_ov}"
                    if free_pages.get(ov_key) is Ok(_) { complete = false; break }
                    if entries.get(ov_key) is Ok(_) { complete = false; break }
                    let ov_kind = if first_ov { pagecodec.PTRMAP_OVERFLOW1 } else { pagecodec.PTRMAP_OVERFLOW2 }
                    let ov_parent = if first_ov { page } else { previous_ov }
                    entries[ov_key] = PtrEntry(kind: ov_kind, parent: ov_parent)
                    let ov_image = source.read_page(snapshot, current_ov)?
                    let ov_decoded = pagecodec.decode_overflow_page(ov_image, current_ov, usable)?
                    let remaining = c.payload_size - payload.len()
                    let take = if ov_decoded.data.len() < remaining { ov_decoded.data.len() } else { remaining }
                    if take <= 0 {
                      return Err(failure.DbError.Corrupt(page: current_ov, message: "schema overflow page holds no data"))
                    }
                    payload = bytes.concat([payload, ov_decoded.data[..take]])
                    if payload.len() == c.payload_size {
                      if ov_decoded.next_page != 0 {
                        return Err(failure.DbError.Corrupt(page: current_ov, message: "schema overflow chain has extra pages"))
                      }
                    } else {
                      if ov_decoded.next_page == 0 {
                        return Err(failure.DbError.Corrupt(page: current_ov, message: "schema overflow chain ends early"))
                      }
                      previous_ov = current_ov
                      first_ov = false
                      current_ov = ov_decoded.next_page
                    }
                  }
                }
                if complete {
                  if payload.len() != c.payload_size {
                    return Err(failure.DbError.Corrupt(page: page, message: "schema cell payload length does not match its declaration"))
                  }
                  let decoded_record = match record.decode(payload) {
                    Ok(parsed) => parsed,
                    Err(failure.DbError.Corrupt {message, ..}) => { return Err(failure.DbError.Corrupt(page: page, message: "malformed schema row: " + message)) },
                    Err(error) => { return Err(error) },
                  }
                  schema_rows += 1
                  if decoded_record.len() >= 4 {
                    match decoded_record[3] {
                      value.SqlInt(root_value) => if root_value > 0 { roots += [root_value] },
                      else => {}
                    }
                  }
                }
              } else if c.overflow_page != null {
                var current_ov = c.overflow_page ?? 0
                var first_ov = true
                var previous_ov = page
                var ov_steps = 0
                while current_ov != 0 {
                  ov_steps += 1
                  if ov_steps > snapshot.page_count + 1 or current_ov < 2 or current_ov > snapshot.page_count or pagecodec.is_lock_byte_page(current_ov, page_size) or pagecodec.is_pointer_map_page(usable, page_size, current_ov) {
                    return Err(failure.DbError.Corrupt(page: page, message: f"overflow page {current_ov} is not a valid page"))
                  }
                  let ov_key = f"{current_ov}"
                  if free_pages.get(ov_key) is Ok(_) or entries.get(ov_key) is Ok(_) { break }
                  let ov_kind = if first_ov { pagecodec.PTRMAP_OVERFLOW1 } else { pagecodec.PTRMAP_OVERFLOW2 }
                  let ov_parent = if first_ov { page } else { previous_ov }
                  entries[ov_key] = PtrEntry(kind: ov_kind, parent: ov_parent)
                  let ov_image = source.read_page(snapshot, current_ov)?
                  let ov_decoded = pagecodec.decode_overflow_page(ov_image, current_ov, usable)?
                  previous_ov = current_ov
                  first_ov = false
                  current_ov = ov_decoded.next_page
                }
              }
            },
            else => { return Err(failure.DbError.Corrupt(page: page, message: "table leaf page has a non-leaf cell")) },
          }
        }
      },
      pagecodec.LeafIndex => {
        for cell in decoded.cells {
          match cell {
            pagecodec.IndexLeaf(c) => {
              if c.overflow_page != null {
                var current_ov = c.overflow_page ?? 0
                var first_ov = true
                var previous_ov = page
                var ov_steps = 0
                while current_ov != 0 {
                  ov_steps += 1
                  if ov_steps > snapshot.page_count + 1 or current_ov < 2 or current_ov > snapshot.page_count or pagecodec.is_lock_byte_page(current_ov, page_size) or pagecodec.is_pointer_map_page(usable, page_size, current_ov) {
                    return Err(failure.DbError.Corrupt(page: page, message: f"overflow page {current_ov} is not a valid page"))
                  }
                  let ov_key = f"{current_ov}"
                  if free_pages.get(ov_key) is Ok(_) or entries.get(ov_key) is Ok(_) { break }
                  let ov_kind = if first_ov { pagecodec.PTRMAP_OVERFLOW1 } else { pagecodec.PTRMAP_OVERFLOW2 }
                  let ov_parent = if first_ov { page } else { previous_ov }
                  entries[ov_key] = PtrEntry(kind: ov_kind, parent: ov_parent)
                  let ov_image = source.read_page(snapshot, current_ov)?
                  let ov_decoded = pagecodec.decode_overflow_page(ov_image, current_ov, usable)?
                  previous_ov = current_ov
                  first_ov = false
                  current_ov = ov_decoded.next_page
                }
              }
            },
            else => { return Err(failure.DbError.Corrupt(page: page, message: "index leaf page has a non-leaf cell")) },
          }
        }
      },
    }
  }
  Ok(TreeScan(entries: entries, roots: roots, schema_rows: schema_rows))
}

proc analyze_header(snapshot: page.Snapshot, db_header: header.DbHeader) -> Result[Analysis, failure.DbError] {
  let usable = snapshot.format.usable_size
  let page_size = snapshot.format.page_size
  let count = snapshot.page_count
  let free = collect_freelist(snapshot, db_header, usable, page_size)?
  var entries: Map[PtrEntry] = {}
  for {key: k, value: ignored} in free.pages {
    entries[k] = PtrEntry(kind: pagecodec.PTRMAP_FREEPAGE, parent: 0)
  }
  let schema = collect_root(snapshot, 1, free.pages, usable, true)?
  for {key: k, value: item} in schema.entries {
    if free.pages.get(k) is Err(_) {
      entries[k] = item
    }
  }
  var roots: List[Int] = [1]
  var max_root = 1
  for root in schema.roots {
    roots += [root]
    if root > max_root { max_root = root }
  }
  for root in schema.roots {
    let root_key = f"{root}"
    if free.pages.get(root_key) is Ok(_) { continue }
    if root < 2 or root > count or pagecodec.is_lock_byte_page(root, page_size) or pagecodec.is_pointer_map_page(usable, page_size, root) {
      return Err(failure.DbError.Corrupt(page: 1, message: f"schema root page {root} is not a valid b-tree page"))
    }
    let tree = collect_root(snapshot, root, free.pages, usable, false)?
    for {key: k, value: item} in tree.entries {
      entries[k] = item
    }
  }
  for number in range(2, count + 1) {
    if pagecodec.is_pointer_map_page(usable, page_size, number) or pagecodec.is_lock_byte_page(number, page_size) { continue }
    let key = f"{number}"
    if entries.get(key) is Err(_) {
      entries[key] = PtrEntry(kind: pagecodec.PTRMAP_FREEPAGE, parent: 0)
    }
  }
  var ptrmap_pages: List[Int] = []
  for number in range(2, count + 1) {
    if pagecodec.is_pointer_map_page(usable, page_size, number) {
      ptrmap_pages += [number]
    }
  }
  var images: Map[Bytes] = {}
  for ptr in ptrmap_pages {
    var octets = zero_list(page_size)
    for number in range(2, count + 1) {
      if number == ptr or pagecodec.is_lock_byte_page(number, page_size) { continue }
      if pagecodec.pointer_map_page(usable, page_size, number) != ptr { continue }
      let key = f"{number}"
      match entries.get(key) {
        Ok(item) => {
          let offset = 5 * (number - ptr - 1)
          if offset < 0 or offset + 5 > usable {
            return Err(failure.DbError.Corrupt(page: ptr, message: "pointer-map entry is outside the page"))
          }
          octets[offset] = item.kind
          octets[offset + 1] = item.parent.word_shr(24).word_and(255)
          octets[offset + 2] = item.parent.word_shr(16).word_and(255)
          octets[offset + 3] = item.parent.word_shr(8).word_and(255)
          octets[offset + 4] = item.parent.word_and(255)
        },
        Err(_) => {}
      }
    }
    let image = match bytes.from_ints(octets) {
      Ok(data) => data,
      Err(error) => { return Err(failure.DbError.Io(operation: "encode pointer map", message: error.message)) }
    }
    images[f"{ptr}"] = image
  }
  Ok(Analysis(entries: entries, roots: roots, max_root: max_root, free_count: free.count, schema_rows: schema.schema_rows, ptrmap_pages: ptrmap_pages, ptrmap_images: images))
}

proc refresh_auto(snapshot: page.Snapshot, candidate: page.Snapshot, limits: transaction.Limits) -> Result[page.Snapshot, failure.DbError] {
  let page1 = source.read_page(candidate, 1)?
  let db_header = header.decode(page1)?
  if !is_auto_header(db_header) {
    return Ok(candidate)
  }
  let analysis = analyze_header(candidate, db_header)?
  var next_header = db_header
  next_header.largest_root_page = analysis.max_root
  next_header.page_count = candidate.page_count
  let prefix = header.encode(next_header)?
  let merged = bytes.concat([prefix, page1[100..]])
  var overlay = candidate.overlay
  overlay["1"] = merged
  for {key: k, value: image} in analysis.ptrmap_images {
    match candidate.overlay.get(k) {
      Ok(_) => { overlay[k] = image },
      Err(_) => {
        let number = k.parse_int() ?? 0
        let existing = match source.read_page(candidate, number) {
          Ok(data) => data,
          Err(_) => bytes.from_text("")
        }
        if existing != image {
          overlay[k] = image
        }
      },
    }
  }
  var added = 0
  for {key: k, value: ignored} in overlay {
    if snapshot.overlay.get(k) is Err(_) {
      added += 1
    }
  }
  if snapshot.overlay.len() + added > limits.dirty_pages {
    return Err(failure.DbError.ResourceLimit(limit: "dirty_pages", message: f"dirtying {added} more pages would exceed the limit of {limits.dirty_pages} with {snapshot.overlay.len()} already dirty"))
  }
  Ok(page.Snapshot(path: candidate.path, base: candidate.base, format: candidate.format, page_count: candidate.page_count, overlay: overlay, frames: candidate.frames, wal_path: candidate.wal_path))
}

## Returns a snapshot with a null path holding a valid empty database with page_size bytes per page, matching what SQLite leaves after vacuuming a fresh database.
export proc new_database(page_size: Int) -> Result[page.Snapshot, failure.DbError] {
  let _ = pagecodec.lock_byte_page(page_size)?
  let empty = header.DbHeader(
    page_size: page_size,
    write_version: 1,
    read_version: 1,
    reserved_bytes: 0,
    usable_size: page_size,
    max_embedded_payload: 64,
    min_embedded_payload: 32,
    leaf_payload_fraction: 32,
    change_counter: 1,
    page_count: 1,
    freelist_trunk: 0,
    freelist_pages: 0,
    schema_cookie: 1,
    schema_format: 0,
    default_cache_size: 0,
    largest_root_page: 0,
    text_encoding: 0,
    user_version: 0,
    incremental_vacuum: 0,
    application_id: 0,
    version_valid_for: 1,
    sqlite_version: 3054001,
  )
  let prefix = header.encode(empty)?
  let page1 = pagecodec.encode(pagecodec.PageContent(kind: pagecodec.LeafTable, cells: [], right_child: null), 1, page_size, page_size, prefix)?
  var overlay: Map[Bytes] = {}
  overlay["1"] = page1
  Ok(page.Snapshot(
    path: null,
    base: page.Generation(change_counter: 1, page_count: 1, wal_salt: null, wal_frame: 0),
    format: page.PageFormat(page_size: page_size, usable_size: page_size),
    page_count: 1,
    overlay: overlay,
    frames: {},
    wal_path: null,
  ))
}

## Validates snapshot as a writable database and returns it unchanged: no WAL frames, page 1 present, and a decodable header whose geometry matches the snapshot and whose auto-vacuum fields are consistent.
export proc open(snapshot: page.Snapshot) -> Result[page.Snapshot, failure.DbError] {
  let _ = load_writable(snapshot)?
  Ok(snapshot)
}

## Decodes the snapshot's database header, refusing WAL frames and a missing page 1. The header is not checked for writing, so auto-vacuum databases still decode.
export proc read_header(snapshot: page.Snapshot) -> Result[header.DbHeader, failure.DbError] {
  if snapshot.frames.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "WAL frames", message: "reading a snapshot with WAL frames is not supported"))
  }
  let page1 = source.read_page(snapshot, 1)?
  decode_header(snapshot, page1)
}

## Returns the pointer-map page numbers inside an auto-vacuum snapshot; empty for databases without auto-vacuum.
export proc pointer_map_pages(snapshot: page.Snapshot) -> Result[List[Int], failure.DbError] {
  let page1 = source.read_page(snapshot, 1)?
  let db_header = header.decode(page1)?
  if !is_auto_header(db_header) {
    return Ok([])
  }
  let usable = snapshot.format.usable_size
  let page_size = snapshot.format.page_size
  var out: List[Int] = []
  for number in range(2, snapshot.page_count + 1) {
    if pagecodec.is_pointer_map_page(usable, page_size, number) {
      out += [number]
    }
  }
  Ok(out)
}

## Returns the header's largest root page field: zero unless the database is auto-vacuum.
export proc largest_root_page(snapshot: page.Snapshot) -> Result[Int, failure.DbError] {
  let db_header = read_header(snapshot)?
  Ok(db_header.largest_root_page)
}

## Replaces one page image in the snapshot overlay, keeping the header's change counter and version-valid-for current. Page 1 keeps the length it was given in data; its header fields must match the snapshot except where noted.
export proc put_page(snapshot: page.Snapshot, number: Int, data: Bytes, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  let loaded = load_writable(snapshot)?
  let current = loaded.header
  let auto = is_auto_header(current)
  let page_size = snapshot.format.page_size
  let usable_size = snapshot.format.usable_size
  if number < 1 or number > snapshot.page_count {
    return Err(failure.DbError.Misuse(message: f"page {number} is outside 1..{snapshot.page_count}"))
  }
  if pagecodec.is_lock_byte_page(number, page_size) {
    return Err(failure.DbError.Misuse(message: f"page {number} is the lock-byte page"))
  }
  if auto and pagecodec.is_pointer_map_page(usable_size, page_size, number) {
    return Err(failure.DbError.Misuse(message: f"page {number} is a pointer-map page"))
  }
  if data.len() != page_size {
    return Err(failure.DbError.Misuse(message: f"page image has {data.len()} bytes, expected {page_size}"))
  }
  if number == 1 {
    let incoming = header.decode(data[..100])?
    header.validate_for_write(incoming)?
    if incoming.page_size != current.page_size or incoming.reserved_bytes != current.reserved_bytes {
      return Err(failure.DbError.Misuse(message: "page 1 header changes the page size or reserved bytes"))
    }
    if incoming.write_version != current.write_version or incoming.read_version != current.read_version {
      return Err(failure.DbError.Misuse(message: "page 1 header changes the journal format versions"))
    }
    if incoming.freelist_trunk != current.freelist_trunk or incoming.freelist_pages != current.freelist_pages {
      return Err(failure.DbError.Misuse(message: "page 1 header changes the freelist; use allocate and free"))
    }
    if incoming.largest_root_page != current.largest_root_page or incoming.incremental_vacuum != current.incremental_vacuum {
      return Err(failure.DbError.Misuse(message: "page 1 header changes the auto-vacuum settings"))
    }
    if incoming.change_counter != current.change_counter {
      return Err(failure.DbError.Misuse(message: "page 1 header change counter does not match the snapshot header"))
    }
    dirty_budget(snapshot, [1], limits)?
    let next_header = with_bump(incoming, snapshot.page_count)
    let candidate = header_snapshot(snapshot, next_header, data[100..], snapshot.overlay, snapshot.page_count)?
    if auto {
      return refresh_auto(snapshot, candidate, limits)
    }
    return Ok(candidate)
  }
  dirty_budget(snapshot, [1, number], limits)?
  let next_counter = (current.change_counter + 1) % 4294967296
  let next_count = snapshot.page_count
  if next_count < 0 or next_count > 4294967295 {
    return Err(failure.DbError.Corrupt(page: 1, message: "header field is outside the unsigned 32-bit range"))
  }
  if auto and current.largest_root_page > next_count {
    return Err(failure.DbError.Unsupported(feature: "auto_vacuum", message: "auto-vacuum largest root page is past the page count"))
  }
  let key = f"{number}"
  var overlay = snapshot.overlay
  let p1 = bytes.with_be(loaded.page1, next_counter, 4, 24)
  let p2 = if p1 != null { bytes.with_be(p1 ?? loaded.page1, next_count, 4, 28) } else { null }
  let p3 = if p2 != null { bytes.with_be(p2 ?? loaded.page1, next_counter, 4, 92) } else { null }
  if p3 == null {
    overlay[key] = data
    let next_header = with_bump(current, next_count)
    let candidate = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, next_count)?
    if auto {
      return refresh_auto(snapshot, candidate, limits)
    }
    return Ok(candidate)
  }
  overlay[key] = data
  overlay["1"] = p3 ?? loaded.page1
  let candidate = snapshot_with_overlay(snapshot, overlay, next_count)
  if auto {
    return refresh_auto(snapshot, candidate, limits)
  }
  Ok(candidate)
}

## Allocates one page, taking the first freelist leaf or trunk when the freelist is non-empty and otherwise growing the database while skipping the lock-byte page and pointer-map pages. The returned snapshot holds a zero image for the allocated page.
export proc allocate(snapshot: page.Snapshot, limits: transaction.Limits = default_limits()) -> Result[page.Allocated, failure.DbError] {
  let loaded = load_writable(snapshot)?
  let current = loaded.header
  let auto = is_auto_header(current)
  let page_size = snapshot.format.page_size
  let usable_size = snapshot.format.usable_size
  let n_free = current.freelist_pages
  if n_free >= snapshot.page_count {
    return Err(failure.DbError.Corrupt(page: 1, message: f"freelist page count {n_free} is not smaller than page count {snapshot.page_count}"))
  }
  let zero = match bytes.zero(page_size) {
    Ok(data) => data
    Err(error) => { return Err(failure.DbError.Io(operation: "zero page", message: error.message)) }
  }
  if n_free == 0 {
    let lock = pagecodec.lock_byte_page(page_size)?
    var grown = snapshot.page_count + 1
    var map_pages: List[Int] = []
    if grown == lock {
      grown += 1
    }
    if auto {
      var scanning = true
      while scanning {
        if grown == lock { grown += 1 }
        if pagecodec.is_pointer_map_page(usable_size, page_size, grown) {
          map_pages += [grown]
          grown += 1
        } else {
          scanning = false
        }
      }
    }
    if grown > 4294967295 {
      return Err(failure.DbError.Full(message: "database page count exceeds the unsigned 32-bit range"))
    }
    var dirty_pages: List[Int] = [1, grown]
    for map_page in map_pages {
      dirty_pages += [map_page]
    }
    dirty_budget(snapshot, dirty_pages, limits)?
    var next_header = with_bump(current, grown)
    next_header.page_count = grown
    var overlay = snapshot.overlay
    for map_page in map_pages {
      overlay[f"{map_page}"] = zero
    }
    overlay[f"{grown}"] = zero
    let candidate = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, grown)?
    if auto {
      let finalized = refresh_auto(snapshot, candidate, limits)?
      return Ok(page.Allocated(snapshot: finalized, page: grown))
    }
    return Ok(page.Allocated(snapshot: candidate, page: grown))
  }
  let trunk_number = current.freelist_trunk
  if trunk_number < 2 or trunk_number > snapshot.page_count or pagecodec.is_lock_byte_page(trunk_number, page_size) or (auto and pagecodec.is_pointer_map_page(usable_size, page_size, trunk_number)) {
    return Err(failure.DbError.Corrupt(page: 1, message: f"freelist trunk {trunk_number} is not an allocatable page"))
  }
  let trunk_image = source.read_page(snapshot, trunk_number)?
  let trunk = pagecodec.decode_freelist_trunk(trunk_image, trunk_number, usable_size)?
  if trunk.leaves.len() == 0 {
    dirty_budget(snapshot, [1, trunk_number], limits)?
    var next_header = with_bump(current, snapshot.page_count)
    next_header.freelist_trunk = trunk.next_trunk
    next_header.freelist_pages = n_free - 1
    var overlay = snapshot.overlay
    overlay[f"{trunk_number}"] = zero
    let candidate = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, snapshot.page_count)?
    if auto {
      let finalized = refresh_auto(snapshot, candidate, limits)?
      return Ok(page.Allocated(snapshot: finalized, page: trunk_number))
    }
    return Ok(page.Allocated(snapshot: candidate, page: trunk_number))
  }
  let allocated = trunk.leaves[0]
  if allocated < 2 or allocated > snapshot.page_count or pagecodec.is_lock_byte_page(allocated, page_size) or (auto and pagecodec.is_pointer_map_page(usable_size, page_size, allocated)) {
    return Err(failure.DbError.Corrupt(page: trunk_number, message: f"freelist leaf {allocated} is not an allocatable page"))
  }
  let remaining = pagecodec.FreelistTrunk(next_trunk: trunk.next_trunk, leaves: trunk.leaves[1..])
  let encoded_trunk = pagecodec.encode_freelist_trunk(remaining, trunk_number, page_size, usable_size)?
  dirty_budget(snapshot, [1, trunk_number, allocated], limits)?
  var next_header = with_bump(current, snapshot.page_count)
  next_header.freelist_pages = n_free - 1
  var overlay = snapshot.overlay
  overlay[f"{trunk_number}"] = encoded_trunk
  overlay[f"{allocated}"] = zero
  let candidate = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, snapshot.page_count)?
  if auto {
    let finalized = refresh_auto(snapshot, candidate, limits)?
    return Ok(page.Allocated(snapshot: finalized, page: allocated))
  }
  Ok(page.Allocated(snapshot: candidate, page: allocated))
}

## Returns page number to the freelist: as a leaf of the first trunk page while that trunk has room, otherwise as a new first trunk page that links to the old one.
export proc free(snapshot: page.Snapshot, number: Int, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  let loaded = load_writable(snapshot)?
  let current = loaded.header
  let auto = is_auto_header(current)
  let page_size = snapshot.format.page_size
  let usable_size = snapshot.format.usable_size
  if number < 2 or number > snapshot.page_count {
    return Err(failure.DbError.Misuse(message: f"page {number} cannot be freed; only pages 2..{snapshot.page_count} can"))
  }
  if pagecodec.is_lock_byte_page(number, page_size) {
    return Err(failure.DbError.Misuse(message: f"page {number} is the lock-byte page"))
  }
  if auto and pagecodec.is_pointer_map_page(usable_size, page_size, number) {
    return Err(failure.DbError.Misuse(message: f"page {number} is a pointer-map page"))
  }
  let n_free = current.freelist_pages
  if n_free >= 4294967295 {
    return Err(failure.DbError.Full(message: "freelist page count exceeds the unsigned 32-bit range"))
  }
  if n_free != 0 {
    let trunk_number = current.freelist_trunk
    if trunk_number < 2 or trunk_number > snapshot.page_count or pagecodec.is_lock_byte_page(trunk_number, page_size) or (auto and pagecodec.is_pointer_map_page(usable_size, page_size, trunk_number)) {
      return Err(failure.DbError.Corrupt(page: 1, message: f"freelist trunk {trunk_number} is not an allocatable page"))
    }
    let trunk_image = source.read_page(snapshot, trunk_number)?
    let trunk = pagecodec.decode_freelist_trunk(trunk_image, trunk_number, usable_size)?
    if number == trunk_number {
      return Err(failure.DbError.Misuse(message: f"page {number} is already a freelist trunk"))
    }
    if trunk.leaves.len() < usable_size / 4 - 8 {
      var leaves = trunk.leaves
      leaves += [number]
      let updated = pagecodec.FreelistTrunk(next_trunk: trunk.next_trunk, leaves: leaves)
      let encoded = pagecodec.encode_freelist_trunk(updated, trunk_number, page_size, usable_size)?
      dirty_budget(snapshot, [1, trunk_number], limits)?
      var next_header = with_bump(current, snapshot.page_count)
      next_header.freelist_pages = n_free + 1
      var overlay = snapshot.overlay
      overlay[f"{trunk_number}"] = encoded
      let candidate = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, snapshot.page_count)?
      if auto {
        return refresh_auto(snapshot, candidate, limits)
      }
      return Ok(candidate)
    }
  }
  let previous_trunk = if n_free != 0 { current.freelist_trunk } else { 0 }
  let new_trunk = pagecodec.FreelistTrunk(next_trunk: previous_trunk, leaves: [])
  let encoded = pagecodec.encode_freelist_trunk(new_trunk, number, page_size, usable_size)?
  dirty_budget(snapshot, [1, number], limits)?
  var next_header = with_bump(current, snapshot.page_count)
  next_header.freelist_trunk = number
  next_header.freelist_pages = n_free + 1
  var overlay = snapshot.overlay
  overlay[f"{number}"] = encoded
  let candidate = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, snapshot.page_count)?
  if auto {
    return refresh_auto(snapshot, candidate, limits)
  }
  Ok(candidate)
}

## Sets the schema cookie in the header and advances the change counter.
export proc set_schema_cookie(snapshot: page.Snapshot, value: Int, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  if value < 0 or value > 4294967295 {
    return Err(failure.DbError.Range(message: f"schema cookie {value} is outside the unsigned 32-bit range"))
  }
  let loaded = load_writable(snapshot)?
  let auto = is_auto_header(loaded.header)
  dirty_budget(snapshot, [1], limits)?
  var next_header = with_bump(loaded.header, snapshot.page_count)
  next_header.schema_cookie = value
  let candidate = header_snapshot(snapshot, next_header, loaded.page1[100..], snapshot.overlay, snapshot.page_count)?
  if auto {
    return refresh_auto(snapshot, candidate, limits)
  }
  Ok(candidate)
}

## Sets the auto-vacuum mode: enabling from none requires an empty one-page database and records SQLite's largest-root marker, switching between FULL and INCREMENTAL on an auto-vacuum database updates the incremental flag, and disabling requires an empty database, all without changing the change counter or schema cookie.
export proc set_auto_vacuum(snapshot: page.Snapshot, mode: Int, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  if mode < 0 or mode > 2 {
    return Err(failure.DbError.Range(message: f"auto_vacuum mode {mode} is outside 0..2"))
  }
  let loaded = load_writable(snapshot)?
  var next_header = loaded.header
  if mode == 0 {
    if is_auto_header(loaded.header) {
      if snapshot.page_count != 1 {
        return Err(failure.DbError.Misuse(message: "auto_vacuum can only be disabled on an empty one-page database"))
      }
      let analysis = analyze_header(snapshot, loaded.header)?
      if analysis.schema_rows != 0 or analysis.free_count != 0 or analysis.roots.len() != 1 {
        return Err(failure.DbError.Misuse(message: "auto_vacuum can only be disabled on an empty database"))
      }
    }
    next_header.largest_root_page = 0
    next_header.incremental_vacuum = 0
  } else if is_auto_header(loaded.header) {
    next_header.incremental_vacuum = if mode == 2 { 1 } else { 0 }
  } else {
    if snapshot.page_count != 1 {
      return Err(failure.DbError.Misuse(message: "auto_vacuum can only be enabled on an empty one-page database"))
    }
    let analysis = analyze_header(snapshot, loaded.header)?
    if analysis.schema_rows != 0 or analysis.free_count != 0 or analysis.roots.len() != 1 {
      return Err(failure.DbError.Misuse(message: "auto_vacuum requires an empty database"))
    }
    next_header.largest_root_page = 1
    next_header.incremental_vacuum = if mode == 2 { 1 } else { 0 }
  }
  dirty_budget(snapshot, [1], limits)?
  let prefix = header.encode(next_header)?
  let merged = bytes.concat([prefix, loaded.page1[100..]])
  var overlay = snapshot.overlay
  overlay["1"] = merged
  let candidate = with_overlay(snapshot, overlay, snapshot.page_count)
  refresh_auto(snapshot, candidate, limits)
}

pure final_db_size(usable: Int, page_size: Int, n_orig: Int, n_free: Int) -> Int {
  let n_entry = usable / 5
  let ptr_page = pagecodec.pointer_map_page(usable, page_size, n_orig)
  let n_ptr = (n_free - n_orig + ptr_page + n_entry) / n_entry
  var n_fin = n_orig - n_free - n_ptr
  let lock = 1073741824 / page_size + 1
  if n_orig > lock and n_fin < lock {
    n_fin -= 1
  }
  while n_fin > 1 and (pagecodec.is_pointer_map_page(usable, page_size, n_fin) or n_fin == lock) {
    n_fin -= 1
  }
  n_fin
}

proc trim_overlay(overlay: Map[Bytes], page_count: Int) -> Map[Bytes] {
  var out: Map[Bytes] = {}
  for {key: key, value: data} in overlay {
    match key.parse_int() {
      Ok(number) => if number <= page_count { out[key] = data },
      Err(_) => { out[key] = data }
    }
  }
  out
}

proc overlay_read(snapshot: page.Snapshot, overlay: Map[Bytes], number: Int) -> Result[Bytes, failure.DbError] {
  source.read_page(with_overlay(snapshot, overlay, snapshot.page_count), number)
}

proc remove_free_page(work: page.Snapshot, db_header: header.DbHeader, target: Int, usable: Int, page_size: Int) -> Result[FreeRemove, failure.DbError] {
  var overlay = work.overlay
  let first = db_header.freelist_trunk
  if first == 0 {
    return Err(failure.DbError.Corrupt(page: 1, message: "freelist is empty"))
  }
  if first == target {
    let image = source.read_page(work, first)?
    let trunk = pagecodec.decode_freelist_trunk(image, first, usable)?
    if trunk.leaves.len() == 0 {
      return Ok(FreeRemove(overlay: overlay, trunk: trunk.next_trunk, pages: db_header.freelist_pages - 1))
    }
    let promoted = trunk.leaves[0]
    let rest = trunk.leaves[1..]
    let new_trunk = pagecodec.FreelistTrunk(next_trunk: trunk.next_trunk, leaves: rest)
    let encoded = pagecodec.encode_freelist_trunk(new_trunk, promoted, page_size, usable)?
    overlay[f"{promoted}"] = encoded
    return Ok(FreeRemove(overlay: overlay, trunk: promoted, pages: db_header.freelist_pages - 1))
  }
  var previous = 0
  var current = first
  var steps = 0
  while current != 0 {
    steps += 1
    if steps > work.page_count + 1 {
      return Err(failure.DbError.Corrupt(page: current, message: "freelist trunk chain cycles"))
    }
    let image = source.read_page(work, current)?
    let trunk = pagecodec.decode_freelist_trunk(image, current, usable)?
    if current == target {
      var replacement = trunk.next_trunk
      if trunk.leaves.len() > 0 {
        let promoted = trunk.leaves[0]
        let rest = trunk.leaves[1..]
        let promoted_trunk = pagecodec.FreelistTrunk(next_trunk: trunk.next_trunk, leaves: rest)
        let encoded_promoted = pagecodec.encode_freelist_trunk(promoted_trunk, promoted, page_size, usable)?
        overlay[f"{promoted}"] = encoded_promoted
        replacement = promoted
      }
      if previous != 0 {
        let prev_image = source.read_page(work, previous)?
        let prev_trunk = pagecodec.decode_freelist_trunk(prev_image, previous, usable)?
        let updated = pagecodec.FreelistTrunk(next_trunk: replacement, leaves: prev_trunk.leaves)
        let encoded_prev = pagecodec.encode_freelist_trunk(updated, previous, page_size, usable)?
        overlay[f"{previous}"] = encoded_prev
      }
      return Ok(FreeRemove(overlay: overlay, trunk: first, pages: db_header.freelist_pages - 1))
    }
    var found = -1
    for i in range(trunk.leaves.len()) {
      if found < 0 and trunk.leaves[i] == target { found = i }
    }
    if found >= 0 {
      var remaining: List[Int] = []
      for i in range(trunk.leaves.len()) {
        if i != found { remaining += [trunk.leaves[i]] }
      }
      let updated = pagecodec.FreelistTrunk(next_trunk: trunk.next_trunk, leaves: remaining)
      let encoded = pagecodec.encode_freelist_trunk(updated, current, page_size, usable)?
      overlay[f"{current}"] = encoded
      return Ok(FreeRemove(overlay: overlay, trunk: first, pages: db_header.freelist_pages - 1))
    }
    previous = current
    current = trunk.next_trunk
  }
  Err(failure.DbError.Corrupt(page: target, message: "free page is not on the freelist"))
}

proc rewrite_child_parent(snapshot: page.Snapshot, overlay: Map[Bytes], parent: Int, old_page: Int, new_page: Int) -> Result[Map[Bytes], failure.DbError] {
  let image = overlay_read(snapshot, overlay, parent)?
  let usable = snapshot.format.usable_size
  let page_size = snapshot.format.page_size
  let decoded = pagecodec.decode(image, parent, usable)?
  var found = false
  var right: Int? = decoded.right_child
  match decoded.kind {
    pagecodec.InteriorTable => {},
    pagecodec.InteriorIndex => {},
    else => { return Err(failure.DbError.Corrupt(page: parent, message: "b-tree parent page is not an interior page")) },
  }
  if right != null and (right ?? 0) == old_page {
    found = true
    let replacement: Int? = new_page
    right = replacement
  }
  var cells_out: List[pagecodec.Cell] = []
  for cell in decoded.cells {
    match cell {
      pagecodec.TableInterior(c) => if c.left_child == old_page {
        found = true
        cells_out += [pagecodec.TableInterior(pagecodec.TableInteriorCell(left_child: new_page, key: c.key))]
      } else {
        cells_out += [cell]
      },
      pagecodec.IndexInterior(c) => if c.left_child == old_page {
        found = true
        cells_out += [pagecodec.IndexInterior(pagecodec.IndexInteriorCell(left_child: new_page, payload_size: c.payload_size, local_payload: c.local_payload, overflow_page: c.overflow_page))]
      } else {
        cells_out += [cell]
      },
      else => { cells_out += [cell] },
    }
  }
  if !found {
    return Err(failure.DbError.Corrupt(page: parent, message: f"parent page {parent} does not point to page {old_page}"))
  }
  var prefix: Bytes? = null
  if parent == 1 { prefix = image[..100] }
  let encoded = pagecodec.encode(pagecodec.PageContent(kind: decoded.kind, cells: cells_out, right_child: right), parent, page_size, usable, prefix)?
  var out = overlay
  out[f"{parent}"] = encoded
  Ok(out)
}

proc rewrite_overflow_parent(snapshot: page.Snapshot, overlay: Map[Bytes], parent: Int, old_page: Int, new_page: Int, parent_is_overflow: Bool) -> Result[Map[Bytes], failure.DbError] {
  let image = overlay_read(snapshot, overlay, parent)?
  let usable = snapshot.format.usable_size
  let page_size = snapshot.format.page_size
  var out = overlay
  if parent_is_overflow {
    let decoded = pagecodec.decode_overflow_page(image, parent, usable)?
    if decoded.next_page != old_page {
      return Err(failure.DbError.Corrupt(page: parent, message: f"overflow page {parent} does not point to page {old_page}"))
    }
    let encoded = pagecodec.encode_overflow_page(pagecodec.OverflowPage(next_page: new_page, data: decoded.data), parent, page_size, usable)?
    out[f"{parent}"] = encoded
    return Ok(out)
  }
  let decoded = pagecodec.decode(image, parent, usable)?
  var found = false
  var cells: List[pagecodec.Cell] = []
  for cell in decoded.cells {
    match cell {
      pagecodec.TableLeaf(c) => if c.overflow_page != null and (c.overflow_page ?? 0) == old_page {
        found = true
        let replacement: Int? = new_page
        cells += [pagecodec.TableLeaf(pagecodec.TableLeafCell(rowid: c.rowid, payload_size: c.payload_size, local_payload: c.local_payload, overflow_page: replacement))]
      } else {
        cells += [cell]
      },
      pagecodec.IndexLeaf(c) => if c.overflow_page != null and (c.overflow_page ?? 0) == old_page {
        found = true
        let replacement: Int? = new_page
        cells += [pagecodec.IndexLeaf(pagecodec.IndexLeafCell(payload_size: c.payload_size, local_payload: c.local_payload, overflow_page: replacement))]
      } else {
        cells += [cell]
      },
      pagecodec.IndexInterior(c) => if c.overflow_page != null and (c.overflow_page ?? 0) == old_page {
        found = true
        let replacement: Int? = new_page
        cells += [pagecodec.IndexInterior(pagecodec.IndexInteriorCell(left_child: c.left_child, payload_size: c.payload_size, local_payload: c.local_payload, overflow_page: replacement))]
      } else {
        cells += [cell]
      },
      else => { cells += [cell] },
    }
  }
  if !found {
    return Err(failure.DbError.Corrupt(page: parent, message: f"parent page {parent} does not point to overflow page {old_page}"))
  }
  var prefix: Bytes? = null
  if parent == 1 { prefix = image[..100] }
  let encoded = pagecodec.encode(pagecodec.PageContent(kind: decoded.kind, cells: cells, right_child: decoded.right_child), parent, page_size, usable, prefix)?
  out[f"{parent}"] = encoded
  Ok(out)
}

## Frees up to max_steps pages from the end of an auto-vacuum database, moving live last pages into free slots and updating pointer maps, parent pointers and the page count as SQLite does.
export proc incremental_vacuum(snapshot: page.Snapshot, max_steps: Int = 2147483647, limits: transaction.Limits = default_limits()) -> Result[VacuumResult, failure.DbError] {
  let loaded = load_writable(snapshot)?
  let current = loaded.header
  if !is_auto_header(current) {
    return Ok(VacuumResult(snapshot: snapshot, steps: 0))
  }
  if max_steps <= 0 {
    return Ok(VacuumResult(snapshot: snapshot, steps: 0))
  }
  let page_size = snapshot.format.page_size
  let usable = snapshot.format.usable_size
  var db_header = current
  var overlay = snapshot.overlay
  var page_count = snapshot.page_count
  var steps = 0
  while steps < max_steps {
    if db_header.freelist_pages == 0 { break }
    let work = with_overlay(snapshot, overlay, page_count)
    let analysis = analyze_header(work, db_header)?
    let n_orig = page_count
    let n_free = db_header.freelist_pages
    if n_free >= n_orig {
      return Err(failure.DbError.Corrupt(page: 1, message: f"freelist page count {n_free} is not smaller than page count {n_orig}"))
    }
    let n_fin = final_db_size(usable, page_size, n_orig, n_free)
    if n_orig < n_fin {
      return Err(failure.DbError.Corrupt(page: 1, message: "incremental vacuum target exceeds the page count"))
    }
    if n_orig <= n_fin {
      return Err(failure.DbError.Corrupt(page: 1, message: "incremental vacuum has no page to release"))
    }
    let last = n_orig
    if pagecodec.is_pointer_map_page(usable, page_size, last) or pagecodec.is_lock_byte_page(last, page_size) {
      var next_count = last - 1
      while next_count >= 1 and (pagecodec.is_pointer_map_page(usable, page_size, next_count) or pagecodec.is_lock_byte_page(next_count, page_size)) {
        next_count -= 1
      }
      if next_count < 1 {
        return Err(failure.DbError.Corrupt(page: 1, message: "incremental vacuum removed every page"))
      }
      overlay = trim_overlay(overlay, next_count)
      page_count = next_count
      db_header.page_count = next_count
      steps += 1
      continue
    }
    let last_key = f"{last}"
    let entry = match analysis.entries.get(last_key) {
      Ok(found) => found,
      Err(_) => { return Err(failure.DbError.Corrupt(page: last, message: "last page has no pointer-map entry")) },
    }
    if entry.kind == pagecodec.PTRMAP_ROOTPAGE {
      return Err(failure.DbError.Corrupt(page: last, message: "incremental vacuum encountered a root page at the end of the database"))
    }
    if entry.kind == pagecodec.PTRMAP_FREEPAGE {
      let removed = remove_free_page(work, db_header, last, usable, page_size)?
      overlay = removed.overlay
      db_header.freelist_trunk = removed.trunk
      db_header.freelist_pages = removed.pages
      var next_count = last - 1
      while next_count >= 1 and (pagecodec.is_pointer_map_page(usable, page_size, next_count) or pagecodec.is_lock_byte_page(next_count, page_size)) {
        next_count -= 1
      }
      if next_count < 1 {
        return Err(failure.DbError.Corrupt(page: 1, message: "incremental vacuum removed every page"))
      }
      overlay = trim_overlay(overlay, next_count)
      page_count = next_count
      db_header.page_count = next_count
      steps += 1
      continue
    }
    var free_target = -1
    var scan = 2
    while scan <= n_fin {
      let scan_key = f"{scan}"
      match analysis.entries.get(scan_key) {
        Ok(item) => if item.kind == pagecodec.PTRMAP_FREEPAGE {
          if free_target < 0 { free_target = scan }
        },
        Err(_) => {}
      }
      if free_target >= 0 { break }
      scan += 1
    }
    if free_target < 0 {
      return Err(failure.DbError.Corrupt(page: 1, message: "incremental vacuum found no free page below the target page count"))
    }
    let i_free = free_target
    let last_image = source.read_page(work, last)?
    let removed = remove_free_page(work, db_header, i_free, usable, page_size)?
    overlay = removed.overlay
    db_header.freelist_trunk = removed.trunk
    db_header.freelist_pages = removed.pages
    overlay[f"{i_free}"] = last_image
    let work2 = with_overlay(snapshot, overlay, page_count)
    if entry.kind == pagecodec.PTRMAP_BTREE {
      overlay = rewrite_child_parent(work2, overlay, entry.parent, last, i_free)?
    } else if entry.kind == pagecodec.PTRMAP_OVERFLOW1 {
      overlay = rewrite_overflow_parent(work2, overlay, entry.parent, last, i_free, false)?
    } else if entry.kind == pagecodec.PTRMAP_OVERFLOW2 {
      overlay = rewrite_overflow_parent(work2, overlay, entry.parent, last, i_free, true)?
    } else {
      return Err(failure.DbError.Corrupt(page: last, message: f"last page has unknown pointer-map type {entry.kind}"))
    }
    var next_count = last - 1
    while next_count >= 1 and (pagecodec.is_pointer_map_page(usable, page_size, next_count) or pagecodec.is_lock_byte_page(next_count, page_size)) {
      next_count -= 1
    }
    if next_count < 1 {
      return Err(failure.DbError.Corrupt(page: 1, message: "incremental vacuum removed every page"))
    }
    overlay = trim_overlay(overlay, next_count)
    page_count = next_count
    db_header.page_count = next_count
    steps += 1
  }
  if steps == 0 {
    return Ok(VacuumResult(snapshot: snapshot, steps: 0))
  }
  let tmp = with_overlay(snapshot, overlay, page_count)
  let page1 = source.read_page(tmp, 1)?
  var final_header = header.decode(page1)?
  final_header.freelist_trunk = db_header.freelist_trunk
  final_header.freelist_pages = db_header.freelist_pages
  final_header.page_count = page_count
  final_header = with_bump(final_header, page_count)
  let prefix = header.encode(final_header)?
  overlay["1"] = bytes.concat([prefix, page1[100..]])
  let candidate = with_overlay(snapshot, overlay, page_count)
  let refreshed = refresh_auto(snapshot, candidate, limits)?
  Ok(VacuumResult(snapshot: refreshed, steps: steps))
}

## Applies SQLite's FULL auto-vacuum commit step: a full auto-vacuum database (largest root page set and incremental flag clear) with free pages moves its live trailing pages into the free slots, empties the freelist and shrinks to the final page count. Other databases are returned unchanged.
export proc auto_vacuum_commit(snapshot: page.Snapshot, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  let loaded = load_writable(snapshot)?
  let current = loaded.header
  if current.largest_root_page == 0 or current.incremental_vacuum != 0 {
    return Ok(snapshot)
  }
  let page_size = snapshot.format.page_size
  let usable = snapshot.format.usable_size
  if pagecodec.is_pointer_map_page(usable, page_size, snapshot.page_count) or pagecodec.is_lock_byte_page(snapshot.page_count, page_size) {
    return Err(failure.DbError.Corrupt(page: snapshot.page_count, message: "auto-vacuum database ends on a pointer-map or lock-byte page"))
  }
  if current.freelist_pages == 0 {
    return Ok(snapshot)
  }
  let vacuumed = incremental_vacuum(snapshot, 2147483647, limits)?
  Ok(vacuumed.snapshot)
}

proc load_writable(snapshot: page.Snapshot) -> Result[Loaded, failure.DbError] {
  if snapshot.frames.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "WAL frames", message: "writing a snapshot with WAL frames is not supported"))
  }
  if snapshot.page_count < 1 {
    return Err(failure.DbError.Corrupt(page: 1, message: "snapshot has no page 1"))
  }
  let page1 = source.read_page(snapshot, 1)?
  let db_header = decode_header(snapshot, page1)?
  header.validate_for_write(db_header)?
  Ok(Loaded(header: db_header, page1: page1))
}

proc decode_header(snapshot: page.Snapshot, page1: Bytes) -> Result[header.DbHeader, failure.DbError] {
  let db_header = header.decode(page1)?
  if db_header.page_size != snapshot.format.page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"header page size {db_header.page_size} does not match snapshot page size {snapshot.format.page_size}"))
  }
  if db_header.usable_size != snapshot.format.usable_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"header usable size {db_header.usable_size} does not match snapshot usable size {snapshot.format.usable_size}"))
  }
  Ok(db_header)
}

pure with_bump(current: header.DbHeader, page_count: Int) -> header.DbHeader {
  var out = current
  let next = (current.change_counter + 1) % 4294967296
  out.change_counter = next
  out.page_count = page_count
  out.version_valid_for = next
  out
}

proc dirty_budget(snapshot: page.Snapshot, pages: List[Int], limits: transaction.Limits) -> Result[Unit, failure.DbError] {
  var needed = 0
  var seen: Map[Bool] = {}
  for number in pages {
    let key = f"{number}"
    if snapshot.overlay.get(key) is Err(_) and seen.get(key) is Err(_) {
      needed += 1
      seen[key] = true
    }
  }
  if snapshot.overlay.len() + needed > limits.dirty_pages {
    return Err(failure.DbError.ResourceLimit(limit: "dirty_pages", message: f"dirtying {needed} more pages would exceed the limit of {limits.dirty_pages} with {snapshot.overlay.len()} already dirty"))
  }
  Ok(())
}

pure snapshot_with_overlay(snapshot: page.Snapshot, overlay: Map[Bytes], page_count: Int) -> page.Snapshot {
  page.Snapshot(
    path: snapshot.path,
    base: snapshot.base,
    format: snapshot.format,
    page_count: page_count,
    overlay: overlay,
    frames: snapshot.frames,
    wal_path: snapshot.wal_path,
  )
}

proc header_snapshot(snapshot: page.Snapshot, db_header: header.DbHeader, page1_tail: Bytes, overlay: Map[Bytes], page_count: Int) -> Result[page.Snapshot, failure.DbError] {
  let prefix = header.encode(db_header)?
  let merged = bytes.concat([prefix, page1_tail])
  var next_overlay = overlay
  next_overlay["1"] = merged
  Ok(snapshot_with_overlay(snapshot, next_overlay, page_count))
}
