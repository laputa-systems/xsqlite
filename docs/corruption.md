# Corruption detection and the page trust boundary

This document states which invariants xsqlite checks on each B-tree access, which it
checks before mutation, and which it leaves to `PRAGMA integrity_check` or `quick_check`.
It applies to the storage tree modules (`src/storage/tree/`), the page codec
(`src/storage/codec/page.xsh`) and the integrity walk (`src/storage/integrity.xsh`).

## Trust boundary: internal images and external pages

A `Snapshot` is the boundary between two kinds of pages:

- **Trusted internal images.** Pages present in `snapshot.overlay` were written into the
  in-memory snapshot by xsqlite's own page machinery in this session (`space.put_page`,
  page allocation, `index_write`/`table_write` page writers, backup or restore into a
  snapshot). Their bytes were produced by our encoders from state we had validated. The
  lazy fast path may trust their header, cell pointer array, key order and decoded record
  contents without re-reading or re-validating the entire page on every access. Local
  per-cell checks still run.
- **Untrusted external pages.** Any page number without an overlay image is read from
  the database file (`source.read_page`). That includes read-only file snapshots opened
  by `source.open_quiescent`, files produced by SQLite or by earlier xsqlite versions,
  and pages reloaded from disk after a generation change or cache invalidation.
  `source.page_is_internal(snapshot, number)` reports which case applies.

The fast path never assumes a page is ours because we wrote a database earlier; only the
in-memory overlay of the current snapshot is trusted. `fast_page.read` marks the result
with `RawPage.internal` and, for an external page, runs the full structural decoder
`pagecodec.decode` over the whole page image before returning the lazy page. The tree
readers and writers then additionally validate every cell record and the page ordering
(and parent bounds where the operation tracks them) for external pages before using or
mutating them. No contract field is needed: the snapshot overlay is the provenance.

## Lazy access checks (trusted pages)

`fast_page.read` parses the header and pointer array and checks: page and usable size,
page kind, header size, cell pointer array count, content offset against the pointer
array, fragment byte count, interior right-child reference (nonzero, 32-bit, not self,
not the lock-byte page), the freeblock chain (bounds, strictly increasing links, size),
and every cell pointer offset against the content area. The cell accessors
(`index_leaf_cell`, `index_interior_cell`, `table_leaf_cell`, `table_leaf_rowid`,
`table_interior_cell`) validate the payload varint, payload size, local length, body
bounds, overflow link reference and overflow link bounds with the same `Corrupt` page
and messages as `pagecodec.decode`. Cell record decoding (`record_fast.decode`) rejects
malformed record headers, bad serial types, truncated bodies and trailing bytes.

Index and table tree walks still validate every page they decode through
`pagecodec.decode`, record decoding, ordering, depth, path cycles and parent bounds
(`index.scan`, `table.scan`, `index_write`/`table_write` structure walk helpers).

## What is checked before mutation

`index_write.insert`/`delete` and `table_write.insert`/`delete` validate the pages on
the path before changing them:

- Trusted internal pages: page kind, depth, cell pointer bounds and local ordering
  around the insertion/removal point and the leaf bounds the path crosses
  (`check_page_local`, `check_existing_local`, `check_table_local`), plus page codec
  geometry through the writers' encoders and split/borrow checks.
- External pages: in addition to the structural `pagecodec.decode` run by
  `fast_page.read`, every cell record on each visited page is decoded and the page's
  key or rowid order and parent bounds are validated with the `validate_sequence` /
  `validate_records` / `validate_page` rules before any mutation. A corrupt external
  page is rejected with `Corrupt` naming the page and never partially mutated.

A page read from a file can therefore be mutated only after its whole image has passed
full validation; an internally written page keeps the lazy fast path and its local
pre-mutation checks.

## Per-operation invariant table

| Operation | Trusted internal page | External file page |
|---|---|---|
| `fast_page.read` | header, pointer array, freeblocks, pointer bounds | plus `pagecodec.decode` over the whole image |
| `index.seek` | visited cells only; parent bounds tracked | every cell record, key order and parent bounds of each visited page |
| `index.seek_scan` | visited cells yielded; bounds tracked | every cell record, key order and parent bounds of each visited page |
| `index.scan` | full `pagecodec.decode`, every record, ordering, bounds, depth, cycles | same |
| `index_write.insert`/`delete` | local neighbor/bound checks, split/borrow validation, page codec geometry | full page records, key order, bounds before mutation plus the local checks |
| `table.seek` | visited cells only; bounds tracked | `pagecodec.decode`, rowid/interior key order, parent bounds, every leaf cell record |
| `table.scan` | full `pagecodec.decode`, ordering, bounds, depth, cycles | same |
| `table_write.insert`/`delete` | local neighbor checks, split validation | full page record bodies and rowid/interior key order before mutation |
| every open/read of a file snapshot | n/a | each page is validated on first fast access as above |
| `PRAGMA integrity_check`/`quick_check` | every allocated b-tree, overflow and freelist page walked once | same |

## What only integrity_check detects

The lazy paths and the per-page external validation do not detect problems that no
visited page reveals, or that require a whole-tree view:

- whole-tree structure errors and cross-page ordering violations between sibling pages
  that no operation reads (an operation fails only when it reaches the corrupt page),
- interior child pointers to pages that are never followed by the operation,
- unreferenced, duplicate or leaked pages, free-page accounting and freelist errors,
- pointer-map errors in auto-vacuum databases,
- cell content errors in pages that are never read by the operation,
- schema/record semantic errors (NOT NULL, CHECK, UNIQUE, foreign keys).

Those are the domain of the structure walks and `PRAGMA integrity_check`/`quick_check`
(`src/storage/integrity.xsh`). A file with corruption in a page no access path touches
is not rejected by that access path; a full scan or an integrity check reaches it and
reports `Corrupt` naming the page.

## Tests

`tests/storage/tree/corruption_boundary_reference.xsh` drives the real lazy entry points
(`fast_page.read` and cell accessors, `index.seek`, `index.seek_scan`, `index.scan`,
`index_write.insert`/`delete`, `table.seek`, `table.scan`, `table_write.insert`/`delete`)
against file-backed external snapshots with a matrix of corrupted pages (header, cell
pointer array, cell payload/record/overflow, freeblock overlap and off-search-path
cells and pages), comparing acceptance or `Corrupt` page and message class with the full
validated decode path, plus an intact-page negative control and a SQLite comparison.
`tests/storage/tree/index_write_reference.xsh`, `table_write_reference.xsh`,
`reference.xsh`, `index.xsh` and `table.xsh` cover the internal-page and structure-walk
behaviour.
