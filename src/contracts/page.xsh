##! Database page and snapshot values shared by the pager, B-tree and catalog.

## Settings fixed by the database header. usable_size is page_size minus the reserved bytes.
export type PageFormat = {page_size: Int, usable_size: Int}

## The committed state a snapshot was read from. wal_salt is null when no WAL frame was visible.
## A writer compares it with the file while holding the write lock and fails with BusySnapshot when it differs, so a stale copy cannot commit.
export type Generation = {change_counter: Int, page_count: Int, wal_salt: Bytes?, wal_frame: Int}

## An immutable logical view of a database. It owns no descriptor or lock and may be copied freely. overlay holds uncommitted pages by decimal page number and takes precedence over WAL frames, which take precedence over the file.
## Changing a page yields another snapshot, so a savepoint is a retained snapshot and a rollback drops the later one.
export type Snapshot = {path: Path?, base: Generation, format: PageFormat, page_count: Int, overlay: Map[Bytes], frames: Map[Int], wal_path: Path?}

## A page number and its complete image.
export type PageImage = {number: Int, data: Bytes}

## A new page and the snapshot that contains it.
export type Allocated = {snapshot: Snapshot, page: Int}
