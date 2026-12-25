##! Writable page space on an immutable snapshot: new databases, page writes, allocation and freeing, and the SQLite freelist and header bookkeeping around them. No file is written and no lock is taken; changed pages live in the snapshot overlay.

use src.contracts.failure
use src.contracts.page as page
use src.contracts.transaction
use src.storage.codec.header
use src.storage.codec.page as pagecodec
use src.storage.tree.source

type Loaded = {header: header.DbHeader, page1: Bytes}

pure default_limits() -> transaction.Limits {
  transaction.Limits(value_bytes: 0, sql_bytes: 0, expression_depth: 0, compound_terms: 0, columns: 0, parameters: 0, trigger_depth: 0, dirty_pages: 1000, sort_rows: 0)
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

## Validates snapshot as a writable database and returns it unchanged: no WAL frames, page 1 present, a decodable header whose geometry matches the snapshot, and no auto-vacuum or incremental-vacuum fields.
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

## Returns the header's largest root page field: zero unless the database is auto-vacuum.
export proc largest_root_page(snapshot: page.Snapshot) -> Result[Int, failure.DbError] {
  let db_header = read_header(snapshot)?
  Ok(db_header.largest_root_page)
}

## Replaces one page image in the snapshot overlay, keeping the header's change counter and version-valid-for current. Page 1 keeps the length it was given in data; its header fields must match the snapshot except where noted.
export proc put_page(snapshot: page.Snapshot, number: Int, data: Bytes, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  let loaded = load_writable(snapshot)?
  let current = loaded.header
  let page_size = snapshot.format.page_size
  if number < 1 or number > snapshot.page_count {
    return Err(failure.DbError.Misuse(message: f"page {number} is outside 1..{snapshot.page_count}"))
  }
  if pagecodec.is_lock_byte_page(number, page_size) {
    return Err(failure.DbError.Misuse(message: f"page {number} is the lock-byte page"))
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
    if incoming.change_counter != current.change_counter {
      return Err(failure.DbError.Misuse(message: "page 1 header change counter does not match the snapshot header"))
    }
    dirty_budget(snapshot, [1], limits)?
    let next_header = with_bump(incoming, snapshot.page_count)
    return header_snapshot(snapshot, next_header, data[100..], snapshot.overlay, snapshot.page_count)
  }
  dirty_budget(snapshot, [1, number], limits)?
  var overlay = snapshot.overlay
  overlay[f"{number}"] = data
  let next_header = with_bump(current, snapshot.page_count)
  header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, snapshot.page_count)
}

## Allocates one page, taking the first freelist leaf or trunk when the freelist is non-empty and otherwise growing the database while skipping the lock-byte page. The returned snapshot holds a zero image for the allocated page.
export proc allocate(snapshot: page.Snapshot, limits: transaction.Limits = default_limits()) -> Result[page.Allocated, failure.DbError] {
  let loaded = load_writable(snapshot)?
  let current = loaded.header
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
    if grown == lock {
      grown += 1
    }
    if grown > 4294967295 {
      return Err(failure.DbError.Full(message: "database page count exceeds the unsigned 32-bit range"))
    }
    dirty_budget(snapshot, [1, grown], limits)?
    var next_header = with_bump(current, grown)
    next_header.page_count = grown
    var overlay = snapshot.overlay
    overlay[f"{grown}"] = zero
    let next_snapshot = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, grown)?
    return Ok(page.Allocated(snapshot: next_snapshot, page: grown))
  }
  let trunk_number = current.freelist_trunk
  if trunk_number < 2 or trunk_number > snapshot.page_count or pagecodec.is_lock_byte_page(trunk_number, page_size) {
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
    let next_snapshot = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, snapshot.page_count)?
    return Ok(page.Allocated(snapshot: next_snapshot, page: trunk_number))
  }
  let allocated = trunk.leaves[0]
  if allocated < 2 or allocated > snapshot.page_count or pagecodec.is_lock_byte_page(allocated, page_size) {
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
  let next_snapshot = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, snapshot.page_count)?
  Ok(page.Allocated(snapshot: next_snapshot, page: allocated))
}

## Returns page number to the freelist: as a leaf of the first trunk page while that trunk has room, otherwise as a new first trunk page that links to the old one.
export proc free(snapshot: page.Snapshot, number: Int, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  let loaded = load_writable(snapshot)?
  let current = loaded.header
  let page_size = snapshot.format.page_size
  let usable_size = snapshot.format.usable_size
  if number < 2 or number > snapshot.page_count {
    return Err(failure.DbError.Misuse(message: f"page {number} cannot be freed; only pages 2..{snapshot.page_count} can"))
  }
  if pagecodec.is_lock_byte_page(number, page_size) {
    return Err(failure.DbError.Misuse(message: f"page {number} is the lock-byte page"))
  }
  let n_free = current.freelist_pages
  if n_free >= 4294967295 {
    return Err(failure.DbError.Full(message: "freelist page count exceeds the unsigned 32-bit range"))
  }
  if n_free != 0 {
    let trunk_number = current.freelist_trunk
    if trunk_number < 2 or trunk_number > snapshot.page_count or pagecodec.is_lock_byte_page(trunk_number, page_size) {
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
      let next_snapshot = header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, snapshot.page_count)?
      return Ok(next_snapshot)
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
  header_snapshot(snapshot, next_header, loaded.page1[100..], overlay, snapshot.page_count)
}

## Sets the schema cookie in the header and advances the change counter.
export proc set_schema_cookie(snapshot: page.Snapshot, value: Int, limits: transaction.Limits = default_limits()) -> Result[page.Snapshot, failure.DbError] {
  if value < 0 or value > 4294967295 {
    return Err(failure.DbError.Range(message: f"schema cookie {value} is outside the unsigned 32-bit range"))
  }
  let loaded = load_writable(snapshot)?
  dirty_budget(snapshot, [1], limits)?
  var next_header = with_bump(loaded.header, snapshot.page_count)
  next_header.schema_cookie = value
  header_snapshot(snapshot, next_header, loaded.page1[100..], snapshot.overlay, snapshot.page_count)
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
  let db_header = header.decode(page1[..100])?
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

proc header_snapshot(snapshot: page.Snapshot, db_header: header.DbHeader, page1_tail: Bytes, overlay: Map[Bytes], page_count: Int) -> Result[page.Snapshot, failure.DbError] {
  let prefix = header.encode(db_header)?
  let merged = bytes.concat([prefix, page1_tail])
  var next_overlay = overlay
  next_overlay["1"] = merged
  Ok(page.Snapshot(
    path: snapshot.path,
    base: snapshot.base,
    format: snapshot.format,
    page_count: page_count,
    overlay: next_overlay,
    frames: snapshot.frames,
    wal_path: snapshot.wal_path,
  ))
}
