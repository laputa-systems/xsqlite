##! Read-only page access and quiescent snapshot opening for B-tree readers. open_quiescent builds a Snapshot without taking any lock, only valid for a quiescent file: it refuses Unsupported when a non-empty -journal or -wal sidecar sits beside the database or the header declares WAL mode, and it is not a safe concurrent open. read_page returns the validated full page image from the overlay first and the file second.

use src.contracts.failure
use src.contracts.page as page
use src.storage.codec.header
use src.storage.codec.page as pagecodec

## Reports whether page_number has an in-memory overlay image written in this session, a trusted internal page; a page without one must be read from the database file and is untrusted external input.
export pure page_is_internal(snapshot: page.Snapshot, page_number: Int) -> Bool {
  match snapshot.overlay.get(f"{page_number}") {
    Ok(_) => true,
    Err(_) => false,
  }
}

## Reads the validated full page image for page_number from snapshot: overlay first, then positioned read; refuses WAL frames, out-of-range pages and the lock-byte page.
export proc read_page(snapshot: page.Snapshot, page_number: Int) -> Result[Bytes, failure.DbError] {
  if snapshot.frames.len() > 0 {
    return Err(failure.DbError.Unsupported(feature: "WAL frames", message: "reading a snapshot with WAL frames is not supported"))
  }
  if page_number < 1 or page_number > snapshot.page_count {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is outside 1..{snapshot.page_count}"))
  }
  if pagecodec.is_lock_byte_page(page_number, snapshot.format.page_size) {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is the lock-byte page"))
  }
  let key = f"{page_number}"
  match snapshot.overlay.get(key) {
    Ok(data) => {
      if data.len() != snapshot.format.page_size {
        return Err(failure.DbError.Corrupt(page: page_number, message: f"overlay page {page_number} has {data.len()} bytes, expected {snapshot.format.page_size}"))
      }
      return Ok(data)
    }
    Err(_) => {}
  }
  let path = snapshot.path
  if path == null {
    return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is missing from the snapshot overlay"))
  }
  let offset = (page_number - 1) * snapshot.format.page_size
  match bytes.read_at(path, offset: offset, length: snapshot.format.page_size, regular: true) {
    Ok(data) => {
      if data.len() != snapshot.format.page_size {
        return Err(failure.DbError.Corrupt(page: page_number, message: f"page {page_number} is shorter than the page size"))
      }
      Ok(data)
    }
    Err(error) => Err(failure.DbError.Io(operation: "read page", message: error.message))
  }
}

## Builds a read-only Snapshot of a quiescent database file without taking any lock; refuses Unsupported for non-empty -journal or -wal sidecars and WAL read version 2; a zero-length file is an empty database with page_count 0 and no pages. Symbolic links are resolved first because SQLite keeps the sidecar files beside the target.
export proc open_quiescent(path: Path) -> Result[page.Snapshot, failure.DbError] {
  let real = match path.resolve() {
    Ok(found) => found
    Err(error) => { return Err(failure.DbError.CantOpen(message: error.message)) }
  }
  let meta = match fs.stat(real, follow_symlinks: true) {
    Ok(stat) => stat
    Err(error) => { return Err(failure.DbError.CantOpen(message: error.message)) }
  }
  refuse_sidecar(real, "-journal", "rollback journal")?
  refuse_sidecar(real, "-wal", "WAL")?
  if meta.size == 0 {
    return Ok(page.Snapshot(
      path: real,
      base: page.Generation(change_counter: 0, page_count: 0, wal_salt: null, wal_frame: 0),
      format: page.PageFormat(page_size: 4096, usable_size: 4096),
      page_count: 0,
      overlay: {},
      frames: {},
      wal_path: null,
    ))
  }
  let header_len = if meta.size < 100 { meta.size } else { 100 }
  let head = match bytes.read_at(real, offset: 0, length: header_len, regular: true) {
    Ok(data) => data
    Err(error) => { return Err(failure.DbError.Io(operation: "read header", message: error.message)) }
  }
  let db_header = header.decode(head)?
  if db_header.read_version == 2 {
    return Err(failure.DbError.Unsupported(feature: "WAL mode", message: "WAL-mode databases are not supported"))
  }
  if meta.size < db_header.page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"database of {meta.size} bytes is shorter than one {db_header.page_size}-byte page"))
  }
  let file_pages = meta.size / db_header.page_size
  let trusted = db_header.page_count > 0 and db_header.version_valid_for == db_header.change_counter
  let page_count = if trusted { db_header.page_count } else { file_pages }
  if meta.size < page_count * db_header.page_size {
    return Err(failure.DbError.Corrupt(page: 1, message: f"database of {meta.size} bytes is shorter than {page_count} pages"))
  }
  Ok(page.Snapshot(
    path: real,
    base: page.Generation(change_counter: db_header.change_counter, page_count: page_count, wal_salt: null, wal_frame: 0),
    format: page.PageFormat(page_size: db_header.page_size, usable_size: db_header.usable_size),
    page_count: page_count,
    overlay: {},
    frames: {},
    wal_path: null,
  ))
}

pure sidecar_path(path: Path, suffix: Str) -> Path {
  let parent = path.parent() ?? p"."
  parent / (path.name() + suffix)
}

proc refuse_sidecar(path: Path, suffix: Str, feature: Str) -> Result[Unit, failure.DbError] {
  let side = sidecar_path(path, suffix)
  let present = match side.exists() {
    Ok(found) => found
    Err(error) => { return Err(failure.DbError.Io(operation: "probe sidecar", message: error.message)) }
  }
  if !present {
    return Ok(())
  }
  let meta = match fs.stat(side, follow_symlinks: true) {
    Ok(stat) => stat
    Err(error) => { return Err(failure.DbError.Io(operation: "stat sidecar", message: error.message)) }
  }
  if meta.size > 0 {
    return Err(failure.DbError.Unsupported(feature: feature, message: f"non-empty {suffix} sidecar exists beside the database"))
  }
  Ok(())
}
