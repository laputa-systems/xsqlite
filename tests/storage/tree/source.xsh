use src.contracts.failure
use src.contracts.page as cpage
use src.storage.codec.header
use src.storage.codec.page as page
use src.storage.tree.source

pure make_header(page_size: Int, change_counter: Int, page_count: Int, version_valid_for: Int, read_version: Int, reserved: Int) -> header.DbHeader {
  header.DbHeader(
    page_size: page_size,
    write_version: 1,
    read_version: read_version,
    reserved_bytes: reserved,
    usable_size: page_size - reserved,
    max_embedded_payload: 64,
    min_embedded_payload: 32,
    leaf_payload_fraction: 32,
    change_counter: change_counter,
    page_count: page_count,
    freelist_trunk: 0,
    freelist_pages: 0,
    schema_cookie: 0,
    schema_format: 4,
    default_cache_size: 0,
    largest_root_page: 0,
    text_encoding: 1,
    user_version: 0,
    incremental_vacuum: 0,
    application_id: 0,
    version_valid_for: version_valid_for,
    sqlite_version: 3054001,
  )
}

proc single_page_file(path: Path, h: header.DbHeader, page_count: Int) -> Result[Bytes, failure.DbError] {
  let raw_header = header.encode(h)?
  let first = page.encode(page.PageContent(kind: page.LeafTable, cells: [], right_child: null), 1, h.page_size, h.usable_size, raw_header)?
  var bytes_list: List[Bytes] = [first]
  var n = 1
  while n < page_count {
    let blank = match bytes.zero(h.page_size) {
      Ok(data) => data
      Err(error) => { return Err(failure.DbError.Io(operation: "zero page", message: error.message)) }
    }
    bytes_list += [blank]
    n += 1
  }
  let whole = bytes.concat(bytes_list)
  match path.write(whole) {
    Ok(_) => Ok(whole)
    Err(error) => Err(failure.DbError.Io(operation: "write database", message: error.message))
  }
}

pure snapshot_with(overlay: Map[Bytes], page_count: Int, page_size: Int) -> cpage.Snapshot {
  cpage.Snapshot(
    path: null,
    base: cpage.Generation(change_counter: 1, page_count: page_count, wal_salt: null, wal_frame: 0),
    format: cpage.PageFormat(page_size: page_size, usable_size: page_size),
    page_count: page_count,
    overlay: overlay,
    frames: {},
    wal_path: null,
  )
}

test source_reads_overlay_before_file_and_bounds { |_|
  tempdir dir {
    let path = dir / "one.db"
    let h = make_header(512, 7, 1, 7, 1, 0)
    let file_image = single_page_file(path, h, 1)?
    let snap = source.open_quiescent(path)?
    assert snap.page_count == 1, "trusted header page count is used"
    assert snap.format.page_size == 512 and snap.format.usable_size == 512, "format comes from the header"
    assert snap.base.change_counter == 7 and snap.base.page_count == 1, "generation records the header state"
    assert (source.read_page(snap, 1)?) == file_image, "page one is read from the file"
    let override = bytes.zero(512)?
    var overlay: Map[Bytes] = {}
    overlay["1"] = override
    let overlaid = cpage.Snapshot(
      path: path,
      base: snap.base,
      format: snap.format,
      page_count: 1,
      overlay: overlay,
      frames: {},
      wal_path: null,
    )
    assert (source.read_page(overlaid, 1)?) == override, "overlay page wins over the file"
    for bad in [-1, 0, 2, 999] {
      let outcome = source.read_page(snap, bad)
      let corrupt = match outcome {
        Err(failure.DbError.Corrupt {..}) => true
        else => false
      }
      assert corrupt, f"page {bad} outside the snapshot is Corrupt"
    }
    let wrong_sized = cpage.Snapshot(
      path: path,
      base: snap.base,
      format: snap.format,
      page_count: 1,
      overlay: {"1": bytes.zero(128)?},
      frames: {},
      wal_path: null,
    )
    let short_overlay = match source.read_page(wrong_sized, 1) {
      Err(failure.DbError.Corrupt {page: 1, ..}) => true
      else => false
    }
    assert short_overlay, "an overlay image of the wrong length is Corrupt naming the page"
  }
}

test source_refuses_wal_frames_and_lock_byte_page { |_|
  let image = bytes.zero(512)?
  var frames: Map[Int] = {}
  frames["1"] = 3
  let wal_snapshot = cpage.Snapshot(
    path: null,
    base: cpage.Generation(change_counter: 1, page_count: 1, wal_salt: null, wal_frame: 3),
    format: cpage.PageFormat(page_size: 512, usable_size: 512),
    page_count: 1,
    overlay: {"1": image},
    frames: frames,
    wal_path: null,
  )
  let unsupported = match source.read_page(wal_snapshot, 1) {
    Err(failure.DbError.Unsupported {..}) => true
    else => false
  }
  assert unsupported, "a snapshot with WAL frames is Unsupported"
  let with_overlay: Map[Bytes] = {"2097153": image}
  let huge = snapshot_with(with_overlay, 2097153, 512)
  let lock_corrupt = match source.read_page(huge, 2097153) {
    Err(failure.DbError.Corrupt {page: 2097153, ..}) => true
    else => false
  }
  assert lock_corrupt, "the lock-byte page is Corrupt even when in range and overlaid"
  let missing = snapshot_with({}, 3, 512)
  let missing_corrupt = match source.read_page(missing, 2) {
    Err(failure.DbError.Corrupt {page: 2, ..}) => true
    else => false
  }
  assert missing_corrupt, "a page absent from a pathless snapshot is Corrupt"
}

test source_refuses_wal_mode_and_sidecars { |_|
  tempdir dir {
    let path = dir / "wal.db"
    let h = make_header(512, 1, 1, 1, 2, 0)
    let raw_header = header.encode(h)?
    let first = page.encode(page.PageContent(kind: page.LeafTable, cells: [], right_child: null), 1, 512, 512, raw_header)?
    path.write(first)?
    let wal_mode = match source.open_quiescent(path) {
      Err(failure.DbError.Unsupported {..}) => true
      else => false
    }
    assert wal_mode, "a header with read version 2 is WAL mode and Unsupported"

    let good = dir / "good.db"
    let _ = single_page_file(good, make_header(512, 1, 1, 1, 1, 0), 1)?
    let wal_side = dir / (good.name() + "-wal")
    wal_side.write(bytes.from_ints([1, 2, 3])?)?
    let busy = match source.open_quiescent(good) {
      Err(failure.DbError.Unsupported {..}) => true
      else => false
    }
    assert busy, "a non-empty -wal sidecar is Unsupported"
    wal_side.write(bytes.zero(0)?)?
    let _ = source.open_quiescent(good)?
    let journal = dir / (good.name() + "-journal")
    journal.write(bytes.from_ints([7])?)?
    let journal_busy = match source.open_quiescent(good) {
      Err(failure.DbError.Unsupported {..}) => true
      else => false
    }
    assert journal_busy, "a non-empty -journal sidecar is Unsupported"
    journal.write(bytes.zero(0)?)?
    let _ = source.open_quiescent(good)?
  }
}

test source_empty_and_header_page_count_rules { |_|
  tempdir dir {
    let empty_path = dir / "empty.db"
    empty_path.write(bytes.zero(0)?)?
    let empty = source.open_quiescent(empty_path)?
    assert empty.page_count == 0, "a zero-length file is an empty database"
    assert empty.format.page_size == 4096 and empty.format.usable_size == 4096, "empty database format is the SQLite default"
    assert source.read_page(empty, 1) is Err(failure.DbError.Corrupt {..}), "an empty database has no page one"

    let mismatch_path = dir / "mismatch.db"
    let _ = single_page_file(mismatch_path, make_header(512, 8, 99, 7, 1, 0), 2)?
    let mismatch = source.open_quiescent(mismatch_path)?
    assert mismatch.page_count == 2, "a stale header page count falls back to the file size"
    let _ = source.read_page(mismatch, 2)?
    assert source.read_page(mismatch, 3) is Err(failure.DbError.Corrupt {..}), "pages beyond the file size are Corrupt"

    let zero_count_path = dir / "zerocount.db"
    let _ = single_page_file(zero_count_path, make_header(512, 3, 0, 3, 1, 0), 2)?
    let zero_count = source.open_quiescent(zero_count_path)?
    assert zero_count.page_count == 2, "a zero header page count uses the file size"

    let short_path = dir / "short.db"
    let _ = single_page_file(short_path, make_header(512, 4, 3, 4, 1, 0), 1)?
    let short = match source.open_quiescent(short_path) {
      Err(failure.DbError.Corrupt {page: 1, ..}) => true
      else => false
    }
    assert short, "a file shorter than its trusted page count is Corrupt"

    let tiny_path = dir / "tiny.db"
    tiny_path.write(bytes.from_ints([1, 2, 3])?)?
    let tiny = match source.open_quiescent(tiny_path) {
      Err(failure.DbError.Corrupt {..}) => true
      else => false
    }
    assert tiny, "a non-empty file shorter than the header is Corrupt"
  }
}

test source_reserved_bytes_keep_full_image { |_|
  tempdir dir {
    let path = dir / "reserved.db"
    let h = make_header(512, 2, 1, 2, 1, 32)
    let image = single_page_file(path, h, 1)?
    let snap = source.open_quiescent(path)?
    assert snap.format.usable_size == 480, "usable size subtracts reserved bytes"
    assert (source.read_page(snap, 1)?).len() == 512, "read_page returns the full page image"
    assert (source.read_page(snap, 1)?) == image, "reserved-byte page image round trips"
  }
}

test a_symlinked_database_uses_the_sidecars_of_its_target { |_|
  tempdir dir {
    (dir / "real").mkdir()?
    (dir / "links").mkdir()?
    let target = dir / "real" / "data.db"
    target.write("")?
    let link = dir / "links" / "data.db"
    link.symlink(to: target)?
    assert source.open_quiescent(link) is Ok(_), "a link to a quiescent database opens"
    (dir / "real" / "data.db-journal").write("pending")?
    assert source.open_quiescent(link) is Err(failure.DbError.Unsupported {..}), "the journal beside the target is seen through the link"
    assert source.open_quiescent(dir / "missing.db") is Err(failure.DbError.CantOpen {..}), "a missing database cannot be opened"
  }
}
