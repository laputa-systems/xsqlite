# Reference-only SQLite oracle

`.work/oracle/adapter` is a reference-only adapter over the pinned SQLite C API. It judges a separate engine; it is not part of the xsqlite production implementation.

## Pinned inputs

| Item | Value |
|---|---|
| Crate | `libsqlite3-sys` `0.40.0` |
| Crate archive SHA-256 | `b06e69070b7e12262b0cd90832f0a7396f142a2b330181255562decf9f0c6215` |
| SQLite version | `3.54.1` |
| SQLite source id | `2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76` |
| Crate archive | `~/.cargo/registry/cache/index.crates.io-*/libsqlite3-sys-0.40.0.crate` |
| Extracted source | `.work/src/libsqlite3-sys-0.40.0/sqlite3/` |
| Adapter binary | `.work/oracle/adapter` |
| Adapter source | `dev/oracle/adapter.c` |
| Build receipt, not tracked | `.work/oracle/receipt.json` |
| Comparison interpreter | `.work/tools/xsh` of the primary checkout, or `XSH_BIN` (pinned `xsh 0.0.1`, revision `aefac4c66738423eabc7269fb7cf824be13aa592`) |

## Build

`sh dev/oracle/build.sh` requires exactly one cached archive, verifies its SHA-256, extracts it to `.work/src`, verifies `SQLITE_VERSION` and `SQLITE_SOURCE_ID` in the extracted `sqlite3.c` and `sqlite3.h`, and compiles the bundled amalgamation with the flags from the crate's `build.rs` bundled path for this platform:

`-DSQLITE_CORE -DSQLITE_DEFAULT_FOREIGN_KEYS=1 -DSQLITE_ENABLE_API_ARMOR -DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_ENABLE_DBSTAT_VTAB -DSQLITE_ENABLE_FTS3 -DSQLITE_ENABLE_FTS3_PARENTHESIS -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_JSON1 -DSQLITE_ENABLE_LOAD_EXTENSION=1 -DSQLITE_ENABLE_RTREE -DSQLITE_ENABLE_STAT4 -DSQLITE_SOUNDEX -DSQLITE_THREADSAFE=1 -DSQLITE_USE_URI -DHAVE_USLEEP=1 -DHAVE_ISNAN -D_POSIX_THREAD_SAFE_FUNCTIONS -DHAVE_LOCALTIME_R`

It writes input digests, SQLite source id, flags, xsh identity, both `pragma compile_options` lists, and every option difference with its cause to `.work/oracle/receipt.json`. It fails closed on digest or source-id mismatch, and on any compile-option difference except the compiler name. The pinned xsh reports the same version, source id, and compile-option set on this host.

## Protocol

One operation per line; fields are separated by TAB (`0x09`); SQL, TEXT/BLOB payloads, paths, column names and error messages are lowercase hexadecimal. Lines end with LF. Maximum line content is 1,048,576 bytes; maximum fields is 4096; maximum bindings per `exec` is 2048. Malformed input exits nonzero without printing `end` for the malformed operation.

Operations:

```
open	CONN	PATHHEX	MODE
close	CONN
exec	CONN	SQLHEX	[VALUE...]
```

- `CONN` is a printable ASCII token of 1..64 bytes, unique among open connections.
- `MODE` is `ro`, `rw`, or `rwc` (`sqlite3_open_v2` without `SQLITE_OPEN_URI`; no busy timeout is set).
- `exec` prepares and runs every statement in `SQLHEX`. Bindings apply positionally to the first statement and its parameter count must equal the number of VALUE fields; later statements receive no bindings.
- Values: `n` NULL; `i<decimal>` signed 64-bit integer; `f<16 lowercase hex>` big-endian IEEE-754 double bits; `t<hex>` UTF-8 text bytes; `b<hex>` blob bytes. Empty `t` and `b` are zero-length text and blob, distinct from `n`.
- Each operation ends with a line `end`, and output is flushed there, so a caller can hold a process open between operations. `open` and `close` print no other line on success; an `open` failure prints `err` then `end`.
- Each statement prints `cols` followed by one TAB-separated hex column name per column (duplicate and empty names preserved; zero columns means bare `cols`), then one `row` line per row with TAB-separated typed cells, then `done<TAB>changes<TAB>last_rowid`. Names and cells are validated by `tests/controls/validate.awk`.
- Cells use the same `n`, `i`, `f`, `t`, `b` encoding. Floats preserve bit patterns, including `-0.0` and infinities; embedded NUL bytes are preserved.
- A statement failure prints `err<TAB>primary<TAB>extended<TAB>messagehex` and stops the remaining statements in that operation. prepare, step, bind and open failures report SQLite primary and extended codes.

`tests/controls/compare.sh EXPECTED ACTUAL` validates both streams against the protocol grammar and requires exact ordered byte equality. It performs no normalization.

## Controls

`sh tests/controls/run.sh` runs `tests/controls/cases.list` positive cases through `.work/oracle/adapter` and compares exact protocol output: storage classes, bindings, constraint errors with extended codes, transaction rollback, reopened file databases, and two connections producing `SQLITE_BUSY`. It then proves `compare.sh` rejects every negative control in `tests/controls/negatives.list` (changed `1`/`1.0`/`'1'` types, missing row, reordered ordered rows, truncated result, missing mutation after reopen, wrong rollback, missing case) and proves the adapter rejects every malformed-input fixture with a nonzero exit.
